"""Unified feature-gated `ServerLimits[Cfg, ...]`, single-budget percentage carving,
analytical Mojo region cell-stride derivation, and zero-magic runtime plan resolution.

Enforces all compile-time budget & feature-gating invariants (negative proofs #19–#31):
- Exact `sum(active pcts) == 100` with every percentage in `0..=100` and `server_pct > 0`.
- Mutual exclusion and completeness between coarse `app_pct` and fine-grained
  `(driver_pct, payload_pct, cleanup_pct, control_pct)`.
- 1:1 feature gating between `Cfg.ExtensionsMask` / WebSocket views and both percentage
  parameters and `*Limits` arguments (`NoneType` = 0 bytes when disabled).
- Exact mutual exclusion between compile-time `memory=` and runtime `memory_bytes=`.
- When `memory > 0`: compile-time root `MemoryPlan` containment, exact Mojo slot-layout
  floors (`PreparedMemory.storage_bytes` + `MemoryLayout.of`), and live Rust
  `comptime_query_*_demand` baseline floors evaluated directly via `mandrill_comptime`.
- At runtime (`resolve_plan()`): strict zero-clamp validation, exact `AsgiMojoDemand.for_app`
  verification, exact `query_*_demand` queries across all active Rust bridges, and automatic
  proportional sub-partition budgeting via `to_budget_for_segment(...)`.
"""

from std.builtin.rebind import rebind_var
from effect import (
    CACHE_LINE_ALIGNMENT,
    Effect,
    MemoryLayout,
    PreparedMemory,
    RawEffectOperation,
    RunContext,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import _FfiSegmentBridgeCtx, _PinnedBox
from asgi import (
    ASGI_PROTOCOL_HTTP1,
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    ASGI_PROTOCOL_HTTP2,
    ASGI_TOKIO_MIN_WORKER_THREADS,
    AsgiExtensions,
    AsgiHostCapacities,
    AsgiMojoDemand,
    AsgiRouteTable,
    AsgiRustDemand,
    AsgiRustSegmentBudget,
    AsgiTokioConfig,
    HostPolicy,
    comptime_query_asgi_demand,
)
from effect_tracing import (
    TRACING_MIN_CONTROL_FRAMES,
    TRACING_SPAN_LEVEL_INFO,
    TracingCapacity,
    TracingDemand,
    TracingSegmentBudget,
    comptime_query_tracing_demand,
)
from effect_otel import (
    OTEL_MIN_CONTROL_FRAMES,
    OtelCapacity,
    OtelDemand,
    OtelExportLimits,
    OtelSegmentBudget,
    comptime_query_otel_demand,
)
from effect_sql import (
    SqlCapacities,
    SqlDemand,
    SqlSegmentBudget,
    comptime_query_sql_demand,
)
from effect_server_identity import (
    IDENTITY_SCOPE_HEADER_BYTES,
    IdentityCapacity,
    IdentityDemand,
    IdentitySegmentBudget,
    comptime_query_identity_demand,
)
from effect_server_web import (
    WebCapacities,
    WebDemand,
    WebSegmentBudget,
    comptime_query_web_demand,
)
from .http.errors import MerError
from .http.response import MerResponse
from .config.actions import (
    ACTION_EXCEPTION_VIEW,
    ACTION_FORBIDDEN_VIEW,
    ACTION_NOTFOUND_VIEW,
    ACTION_VIEW,
    MerActionSpec,
    static_str_eq,
)
from .config.budget import (
    MerBudgetError,
    MerSegmentPlan,
    MerSlotLayout,
    _is_pow2,
    validate_asgi_rust_demand,
    validate_identity_demand,
    validate_otel_demand,
    validate_sql_demand,
    validate_tracing_demand,
    validate_web_demand,
)
from .config.configurator import MerConfigSpec
from .config.conflicts import resolve_conflicts
from .config.env import MerEnv, MerServices
from .config.request_state import MerRequestState
from .config.ext_limits import (
    CacheLimits,
    IdentityLimits,
    OtelLimits,
    SqlLimits,
    TracingLimits,
    WebSecurityLimits,
    WsLimits,
)
from .config.extensions import (
    MER_CACHE_SEG_MASK,
    MER_EXT_AVAILABILITY,
    MER_EXT_DASHBOARD,
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_ENDPOINTS,
    MER_EXT_MAX_TASKS,
    MER_EXT_OTEL,
    MER_EXT_PROMETHEUS,
    MER_EXT_SQL,
    MER_EXT_TRACING,
    MER_EXT_WEB_SECURITY,
    MER_WEB_SEG_MASK,
    ext_has,
    ext_needs_cache_seg,
    ext_needs_identity_seg,
    ext_needs_otel_seg,
    ext_needs_sql_seg,
    ext_needs_tracing_seg,
    ext_needs_web_seg,
    validate_extension_dependencies,
)
from .config.introspector import (
    MerIntrospector,
    resolve_effective_renderer_name,
)


# ---------------------------------------------------------------------------
# 1. Authoritative Cited Protocol, Runtime & Structural Constants
# ---------------------------------------------------------------------------

# RFC 9113 §4.2 minimum HTTP/2 `SETTINGS_MAX_FRAME_SIZE` (2^14 octets).
comptime RFC9113_HTTP2_MIN_FRAME_BYTES: Int = 16384

# RFC 9113 §4.2 maximum HTTP/2 `SETTINGS_MAX_FRAME_SIZE` (2^24 - 1 octets).
comptime RFC9113_HTTP2_MAX_FRAME_BYTES: Int = 16777215

# RFC 9113 §6.5.2 default HTTP/2 `SETTINGS_HEADER_TABLE_SIZE` (4096 octets).
comptime RFC9113_HTTP2_HEADER_TABLE_BYTES: Int = 4096

# RFC 9113 §6.9.1 maximum HTTP/2 flow-control window size (2^31 - 1 octets).
comptime RFC9113_HTTP2_MAX_WINDOW_BYTES: Int = 2147483647

# Minimum HTTP/1.1 read buffer size required by `crates/effect_server::host`
# (`mpkgs/asgi/rust/src/demand.rs::HTTP1_MIN_READ_BUFFER_BYTES`).
comptime HTTP1_MIN_READ_BUFFER_BYTES: Int = 8192

# Exact structural `Effect` frames per Mer HTTP invocation:
# `_on_mer_scope` + `excview_tween` + `commit_response_to_handle` + pinned headers + view lift.
comptime MER_STRUCTURAL_DRIVER_SLOTS_PER_INV: Int = 16

# Exact structural cancellation + response-handle cleanup slots per invocation.
comptime MER_STRUCTURAL_CLEANUP_SLOTS_PER_INV: Int = 2

# Exact structural live allocations per request in `MerAsgiPayloadSeg`:
# body + pinned headers + cookie/capture scratch + renderer scratch.
comptime MER_PAYLOAD_CONCURRENT_ALLOCS_PER_REQ: Int = 4

# Exact architectural maximum of an unsigned 32-bit C-ABI capacity (2^32 - 1).
comptime _MAX_U32_INT: Int = (Int(1) << 32) - 1

# Exact core structural control objects reserved in `MerControlSeg`:
# 1 `MerServices` + 1 `MerUrlDispatcher`/`MerCompiledDispatch` + 1 `AsgiRouteTable`
# + 1 `AsgiExtensions`.
comptime _MER_CORE_CONTROL_SLOTS: Int = 4

# Exact structural control slot byte size for `MerProcessAllocCtrlSeg`
# (`activate_rust_global_allocator` pins 1 `_PinnedBox[_FfiSegmentBridgeCtx[1]]`).
comptime _PROCESS_ALLOC_CTRL_SLOT_BYTES: Int = MemoryLayout.of[
    _PinnedBox[_FfiSegmentBridgeCtx[1]]
]().size()


# ---------------------------------------------------------------------------
# 1b. Exact Minimal Valid Baseline Capacities for Comptime Rust Demand Queries
# ---------------------------------------------------------------------------
# These minimal unit capacities (1 connection / 1 worker floor / 1 span / 1 row /
# 1 record) evaluate the true lower bound of every active Rust bridge directly via
# `mandrill_comptime_query_demand_v1` at `mojo build` `comptime` — zero Zig codegen
# and zero synthetic floors.


def _comptime_base_tokio() -> AsgiTokioConfig:
    return AsgiTokioConfig(
        worker_threads=ASGI_TOKIO_MIN_WORKER_THREADS,
        max_blocking_threads=ASGI_TOKIO_MIN_WORKER_THREADS,
        task_admission_limit=UInt32(4),
        blocking_admission_limit=ASGI_TOKIO_MIN_WORKER_THREADS,
        prepared_timers=UInt32(0),
        install_os_signal_cancel=False,
        diag_entries=UInt32(0),
        diag_messages=UInt32(0),
        diag_bytes_per_message=UInt32(0),
        diag_snapshots=UInt32(0),
    )


def _comptime_base_host_caps[has_ws: Bool]() -> AsgiHostCapacities:
    comptime ws_conns = UInt32(1) if has_ws else UInt32(0)
    comptime ws_bytes = UInt32(1024) if has_ws else UInt32(0)
    comptime ws_max_write = UInt32(2048) if has_ws else UInt32(0)
    return AsgiHostCapacities(
        max_connections=UInt32(1),
        max_concurrent_requests=UInt32(1),
        max_queued_requests=UInt32(0),
        queue_wait_ms=UInt32(0),
        body_frames_per_request=UInt32(1),
        max_body_chunk_bytes=UInt32(HTTP1_MIN_READ_BUFFER_BYTES),
        native_byte_buffers=UInt32(0),
        native_bytes_per_buffer=UInt32(0),
        max_response_header_fields=UInt32(1),
        max_response_header_bytes=UInt32(RFC9113_HTTP2_HEADER_TABLE_BYTES),
        max_ws_connections=ws_conns,
        ws_max_message_bytes=ws_bytes,
        ws_read_buffer_bytes=ws_bytes,
        ws_write_buffer_bytes=ws_bytes,
        ws_max_write_buffer_bytes=ws_max_write,
        ws_max_frame_bytes=ws_bytes,
        max_scope_extensions=UInt32(1),
        drain_timeout_ms=UInt32(1000),
        http1_header_timeout_ms=UInt32(0),
        idle_timeout_ms=UInt32(0),
        protocols=ASGI_PROTOCOL_HTTP1,
        enable_websockets=has_ws,
        enable_lifespan=True,
    )


def _comptime_base_tracing_cap() -> TracingCapacity:
    return TracingCapacity(
        spans=1,
        name_bytes=1,
        annotations=0,
        annotation_bytes=0,
        controls_frames=TRACING_MIN_CONTROL_FRAMES,
        diagnostic_entries=1,
        diagnostic_message_bytes=1,
        diagnostic_snapshots=1,
        span_level=TRACING_SPAN_LEVEL_INFO,
    )


def _comptime_base_otel_cap() -> OtelCapacity:
    return OtelCapacity(
        spans=1,
        name_bytes=1,
        annotations=0,
        annotation_bytes=0,
        signal_records=1,
        signal_record_bytes=1,
        event_name_bytes=1,
        signal_attributes=1,
        signal_links=0,
        metric_descriptors=1,
        metric_series_per_descriptor=1,
        metric_drafts=1,
        metric_labels_per_series=1,
        metric_label_bytes_per_series=1,
        propagation_carriers=1,
        propagation_fields=1,
        propagation_values=1,
        propagation_bytes=1,
        export_batches=1,
        export_bytes_per_batch=1,
        controls_frames=OTEL_MIN_CONTROL_FRAMES,
        diagnostic_entries=1,
        diagnostic_message_bytes=1,
        diagnostic_snapshots=1,
        lifecycle_additional_observers=0,
        shutdown_workers=1,
        shutdown_panic_bytes=1,
        shutdown_worker_stack_bytes=64 * 1024,
        parker_slots=1,
        run_frame_size=RFC9113_HTTP2_HEADER_TABLE_BYTES,
        blocking_queue_capacity=1,
        blocking_workers=1,
        context_slots=1,
    )


def _comptime_base_sql_cap() -> SqlCapacities:
    return SqlCapacities(
        max_connections=UInt32(1),
        sessions=UInt32(1),
        frames_per_session=UInt32(1),
        row_lanes=UInt32(1),
        rows_per_lane=UInt32(1),
        max_columns_per_row=UInt32(1),
        bytes_per_row=UInt32(1),
        column_name_bytes=UInt32(1),
        column_type_bytes=UInt32(1),
        prepared_statements=UInt32(1),
        statement_sql_bytes=UInt32(1),
        statement_bindings=UInt32(1),
        statement_binding_bytes=UInt32(1),
        prepared_batches=UInt32(1),
        statements_per_batch=UInt32(1),
        result_outputs=UInt32(1),
        rows_per_output=UInt32(1),
        cleanup_buffers=UInt32(1),
        cleanup_retained_entries=UInt32(0),
        panic_slots=UInt32(0),
        panic_bytes_per_message=UInt32(0),
        recipe_frames=UInt32(2),
    )


def _comptime_base_identity_cap() -> IdentityCapacity:
    return IdentityCapacity(
        workflow_admission=UInt32(1),
        password_workers=UInt32(1),
        password_managers=UInt32(1),
        max_blocking_threads=UInt32(1),
        invocations=UInt32(1),
        security_records_per_invocation=UInt32(1),
        security_record_bytes=UInt32(IDENTITY_SCOPE_HEADER_BYTES),
        record_operations=UInt32(1),
        record_bytes=UInt32(IDENTITY_SCOPE_HEADER_BYTES),
        challenge_capacity=UInt32(1),
        scope_payload_bytes=UInt32(IDENTITY_SCOPE_HEADER_BYTES),
        result_text_bytes=UInt32(IDENTITY_SCOPE_HEADER_BYTES),
        grants_per_admitted_lane=UInt32(1),
    )


def _comptime_base_web_cap() -> WebCapacities:
    return WebCapacities(
        method_override_form_bytes=UInt32(0),
        method_override_form_fields=UInt32(0),
        prometheus_max_scrapes=UInt32(0),
        prometheus_output_bytes=UInt32(0),
        prometheus_collector_capacity=UInt32(0),
        prometheus_metric_name_bytes=UInt32(0),
        prometheus_body_frames=UInt32(0),
        prometheus_body_chunk_bytes=UInt32(0),
        prometheus_host_drain_timeout_ms=UInt32(0),
        prometheus_panic_message_bytes=UInt32(0),
        max_csp_header_bytes=UInt32(0),
        max_concurrent_requests=UInt32(1),
        diagnostics_concurrency=UInt32(0),
        sql_probe_concurrency=UInt32(0),
        prometheus_enabled=False,
        auth_max_in_flight=UInt32(0),
        auth_queue_limit=UInt32(0),
    )


# ---------------------------------------------------------------------------
# 2. Pure `comptime`-Evaluable Integer & `PreparedMemory` Layout Helpers
# ---------------------------------------------------------------------------


@inline(.always)
def _max_int(a: Int, b: Int) -> Int:
    return a if a >= b else b


@inline(.always)
def _rebind_limits_ref[
    In: AnyType, //, Out: AnyType, o: Origin
](ref target: In) -> ref[o] Out:
    comptime assert (
        Out == In
    ), "conditional ServerLimits projection type mismatch"
    return Pointer[Out, o](unsafe_from_address=Int(Pointer(to=target)))[]


def _isqrt(n: Int) -> Int:
    """Exact overflow-free integer floor square root `floor(sqrt(n))` (`comptime`-safe).
    """
    if n <= 0:
        return 0
    var bit = 1
    while bit <= (n >> 2):
        bit <<= 2
    var rem = n
    var res = 0
    while bit != 0:
        if rem >= res + bit:
            rem -= res + bit
            res = (res >> 1) + bit
        else:
            res >>= 1
        bit >>= 2
    return res


def _align_down(n: Int, alignment: Int) -> Int:
    """Align `n` down to a multiple of positive `alignment` (`0` for `n <= 0`).
    """
    if n <= 0 or alignment <= 0:
        return 0
    return (n // alignment) * alignment


def _align_up(n: Int, alignment: Int) -> Int:
    """Overflow-safe align `n` up to a multiple of positive `alignment` (`0` for `n <= 0`).
    """
    if alignment <= 0:
        return n
    if n <= 0:
        return 0
    var rem = n % alignment
    if rem == 0:
        return n
    var pad = alignment - rem
    if n > Int.max - pad:
        return Int.max
    return n + pad


def _comptime_prepared_storage_bytes(
    capacity: Int,
    slot_bytes: Int,
    alignment: Int = CACHE_LINE_ALIGNMENT,
) -> Int:
    """Pure `comptime`-evaluable exact delegation to `PreparedMemory.storage_bytes` (`-1` on error).
    """
    try:
        return PreparedMemory.storage_bytes(capacity, slot_bytes, alignment)
    except:
        return -1


def _prepared_record_bytes() -> Int:
    """Derive exact `size_of[_Record]()` directly from `PreparedMemory.storage_bytes`.

    Because `storage_bytes(N, A, A) = align_up(H + N * R, A) + N * A`, choosing `N = A`
    shifts `H` by the exact multiple `A * R`, yielding `R = (storage_bytes(A, A, A) -
    storage_bytes(0, A, A) - A * A) // A` with zero private struct mirrors.
    """
    comptime A = CACHE_LINE_ALIGNMENT
    var s0 = _comptime_prepared_storage_bytes(0, A, A)
    var sn = _comptime_prepared_storage_bytes(A, A, A)
    if s0 < 0 or sn < 0:
        return -1
    var delta = sn - s0 - (A * A)
    if delta <= 0:
        return -1
    return delta // A


def _pct_slice_bytes(usable_bytes: Int, pct: Int, alignment: Int) -> Int:
    """Overflow-safe `align_down(floor(usable_bytes * pct / 100), alignment)`.
    """
    if usable_bytes <= 0 or pct <= 0 or alignment <= 0:
        return 0
    var raw: Int
    if usable_bytes > Int.max // pct:
        raw = (usable_bytes // 100) * pct
    else:
        raw = (usable_bytes * pct) // 100
    return _align_down(raw, alignment)


def optimal_region_cell_bytes(
    segment_bytes: Int,
    live_allocs: Int,
    alignment: Int = CACHE_LINE_ALIGNMENT,
) -> Int:
    """Analytical calculus-optimal cell stride `S* = align_up(isqrt(B * R // k), alignment)`.

    Minimizes `PreparedMemory` per-cell record overhead (`(B / S) * size_of[_Record]()`)
    plus worst-case concurrent cell-rounding slack (`k * S`), floored strictly at `alignment`
    (the minimum valid non-zero cell stride of `PreparedMemory`).
    """
    if alignment <= 0 or not _is_pow2(alignment):
        return 0
    if segment_bytes <= 0 or live_allocs <= 0:
        return alignment
    var record_bytes = _prepared_record_bytes()
    if record_bytes <= 0:
        return alignment
    var numer: Int
    if segment_bytes > Int.max // record_bytes:
        numer = (segment_bytes // live_allocs) * record_bytes
    else:
        numer = (segment_bytes * record_bytes) // live_allocs
    var raw = _isqrt(numer)
    var aligned = _align_up(raw, alignment)
    if aligned < alignment:
        return alignment
    return aligned


def max_slots_fitting_bytes(
    segment_bytes: Int,
    slot_bytes: Int,
    alignment: Int = CACHE_LINE_ALIGNMENT,
) -> Int:
    """Exact largest `capacity >= 0` with `PreparedMemory.storage_bytes(capacity, slot_bytes, alignment) <= segment_bytes`.
    """
    if (
        segment_bytes <= 0
        or slot_bytes < 0
        or alignment <= 0
        or not _is_pow2(alignment)
    ):
        return 0
    var base = _comptime_prepared_storage_bytes(0, slot_bytes, alignment)
    if base < 0 or segment_bytes < base:
        return 0
    var stride = _align_up(slot_bytes, alignment)
    if stride == 0:
        stride = alignment
    var hi = (segment_bytes - base) // stride
    var lo = 0
    while lo < hi:
        var mid = lo + ((hi - lo + 1) // 2)
        var need = _comptime_prepared_storage_bytes(mid, slot_bytes, alignment)
        if need >= 0 and need <= segment_bytes:
            lo = mid
        else:
            hi = mid - 1
    return lo


# ---------------------------------------------------------------------------
# 3. `comptime` Structural Inspection Helpers Over `Cfg: MerConfigSpec`
# ---------------------------------------------------------------------------


def cfg_has_websockets[Cfg: MerConfigSpec]() -> Bool:
    """Return True iff `Cfg` registers at least one active WebSocket view."""
    return (
        MerIntrospector[
            Cfg.ActionsType, Cfg.ExtensionsMask
        ].websocket_view_count()
        > 0
    )


def cfg_has_streaming_renderer[Cfg: MerConfigSpec]() -> Bool:
    """Return True iff any active view resolves to `html_stream`, `suspense`, or `datastar_sse`.
    """
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_VIEW
            or flat[i].Kind == ACTION_EXCEPTION_VIEW
            or flat[i].Kind == ACTION_NOTFOUND_VIEW
            or flat[i].Kind == ACTION_FORBIDDEN_VIEW
        ):
            comptime if resolved.is_active(i):
                comptime eff = resolve_effective_renderer_name[
                    Cfg.ActionsType, flat[i].RendererName
                ]()
                comptime if (
                    static_str_eq(eff, StaticString("html_stream"))
                    or static_str_eq(eff, StaticString("suspense"))
                    or static_str_eq(eff, StaticString("datastar_sse"))
                ):
                    return True
    return False


def cfg_scope_extension_count[Cfg: MerConfigSpec]() -> Int:
    """Exact structural `AsgiScope` extension count projected per request.

    `1` (`EXT_ASGI_ROUTE_MATCH`) + `1` if OTel + `1` if Identity
    + `2` if WebSecurity (`EXT_WEB_NONCE` + `EXT_WEB_FORWARDED`).
    """
    comptime ext = Cfg.ExtensionsMask
    return (
        1
        + Int(ext_needs_otel_seg(ext))
        + Int(ext_needs_identity_seg(ext))
        + 2 * Int(ext_has(ext, MER_EXT_WEB_SECURITY))
    )


def cfg_structural_control_slots[Cfg: MerConfigSpec]() -> Int:
    """Exact structural count of host-lifetime objects reserved in `MerControlSeg`.

    Counts:
    - Core (4): `MerServices` + `MerUrlDispatcher`/`MerCompiledDispatch` + `AsgiRouteTable`
      + `AsgiExtensions`.
    - Tracing (+2): `_FfiSegmentBridgeCtx` + `RustTracingBackend` owner.
    - OTel (+5): `_FfiSegmentBridgeCtx` + `_OtelBridgeOwner` + `Diagnostics._State`
      + `Tracer[OtelTracingAdapter]` backend slot + `Logger[OtelLoggingAdapter]` backend slot.
    - SQL (+2): `_FfiSegmentBridgeCtx` + `SqlClient` owner.
    - Identity (+3, +1 if `MER_EXT_IDENTITY_ENDPOINTS`): `_FfiSegmentBridgeCtx`
      + `IdentityHandle` owner + `IdentityAsgiHook` owner (+ optional endpoints mount).
    - Web (+2, +1 if `MER_EXT_WEB_SECURITY`, +1 if `MER_EXT_PROMETHEUS`):
      `_FfiSegmentBridgeCtx` + `WebRuntimeHandle` owner + optional hook / Prometheus host.
    - SharedTokioRuntime (+1 when SQL, Identity, or Prometheus requires a shared Tokio handle).
    - MAX CPU tasks (+1 when `MER_EXT_MAX_TASKS` is enabled).
    """
    comptime ext = Cfg.ExtensionsMask
    var slots = _MER_CORE_CONTROL_SLOTS
    comptime if ext_needs_tracing_seg(ext):
        slots += 2
    comptime if ext_needs_otel_seg(ext):
        slots += 5
    comptime if ext_needs_sql_seg(ext):
        slots += 2
    comptime if ext_needs_identity_seg(ext):
        slots += 3
        comptime if ext_has(ext, MER_EXT_IDENTITY_ENDPOINTS):
            slots += 1
    comptime if ext_needs_web_seg(ext):
        slots += 2
        comptime if ext_has(ext, MER_EXT_WEB_SECURITY):
            slots += 1
        comptime if ext_has(ext, MER_EXT_PROMETHEUS):
            slots += 1
    comptime if (
        ext_needs_sql_seg(ext)
        or ext_needs_identity_seg(ext)
        or ext_has(ext, MER_EXT_PROMETHEUS)
    ):
        slots += 1
    comptime if ext_has(ext, MER_EXT_MAX_TASKS):
        slots += 1
    return slots


def _cfg_control_slot_layout[Cfg: MerConfigSpec]() -> MemoryLayout:
    """Exact compile-time `MemoryLayout` envelope for `MerControlSeg` slots."""
    comptime Svc = MerServices[
        Cfg.ExtensionsMask,
        Cfg.IdentityCapsMask,
        Cfg.IdentityPoliciesMask,
        Cfg.TaskWidthValue,
        Cfg.AppStateType,
    ]
    comptime Bridge = _PinnedBox[_FfiSegmentBridgeCtx[1]]
    comptime ReqState = MerRequestState
    return (
        MemoryLayout.of[Svc]()
        .maximum(MemoryLayout.of[ReqState]())
        .maximum(MemoryLayout.of[Bridge]())
        .maximum(MemoryLayout.of[AsgiRouteTable]())
        .maximum(MemoryLayout.of[AsgiExtensions]())
    )


def cfg_control_slot_bytes[Cfg: MerConfigSpec]() -> Int:
    """Exact compile-time slot byte width for `MerControlSeg` (`>= MemoryLayout.of[MerServices]().size()`).
    """
    return _cfg_control_slot_layout[Cfg]().size()


def _cfg_base_driver_layout[
    Cfg: MerConfigSpec, E: Movable & Deinitable
]() -> MemoryLayout:
    """Exact compile-time `MemoryLayout` envelope for `MerAsgiDriverSeg` slots.
    """
    comptime CfgEnv = MerEnv[
        Cfg.ExtensionsMask,
        Cfg.IdentityCapsMask,
        Cfg.IdentityPoliciesMask,
        Cfg.TaskWidthValue,
        Cfg.AppStateType,
    ]
    return (
        AsgiMojoDemand.driver_slot_layout_comptime[MerError[E], CfgEnv]()
        .maximum(
            MemoryLayout.of[
                RawEffectOperation[MerResponse, MerError[E], CfgEnv]
            ]()
        )
        .maximum(
            Effect[MerResponse, MerError[E], CfgEnv].sync_execution_layout()
        )
        .maximum(MemoryLayout.of[RunContext]())
    )


def _cfg_base_cleanup_layout[
    Cfg: MerConfigSpec, E: Movable & Deinitable
]() -> MemoryLayout:
    """Exact compile-time `MemoryLayout` envelope for `MerAsgiCleanupSeg` slots.
    """
    return AsgiMojoDemand.cleanup_slot_layout_comptime().maximum(
        _cfg_base_driver_layout[Cfg, E]()
    )


def _check_u32_range(
    value: Int,
    detail: StaticString,
    seg_name: StaticString,
) raises MerBudgetError -> UInt32:
    if value < 0 or value > _MAX_U32_INT:
        raise MerBudgetError.invalid_layout(detail, seg_name)
    return UInt32(value)


def _check_positive_u32_range(
    value: Int,
    detail: StaticString,
    seg_name: StaticString,
) raises MerBudgetError -> UInt32:
    if value <= 0 or value > _MAX_U32_INT:
        raise MerBudgetError.invalid_layout(detail, seg_name)
    return UInt32(value)


# ---------------------------------------------------------------------------
# 4. Fully Resolved Runtime Plan (`MerResolvedPlan`)
# ---------------------------------------------------------------------------


struct MerResolvedPlan(Movable, UnsafeAuditedCapture):
    """Fully validated, zero-magic runtime memory & host plan produced by `ServerLimits.resolve_plan()`.
    """

    var total_root_bytes: Int
    var root_alignment: Int
    var segment_plan: MerSegmentPlan
    var tokio_config: AsgiTokioConfig
    var host_capacities: AsgiHostCapacities
    var host_policy: HostPolicy
    var asgi_rust_budget: AsgiRustSegmentBudget
    var max_response_headers: Int
    var max_problem_bytes: Int
    var max_render_bytes: Int

    # Optional resolved per-extension budgets & capacities (`None` when disabled)
    var tracing_cap: Optional[TracingCapacity]
    var tracing_budget: Optional[TracingSegmentBudget]
    var otel_cap: Optional[OtelCapacity]
    var otel_limits: Optional[OtelExportLimits]
    var otel_budget: Optional[OtelSegmentBudget]
    var sql_cap: Optional[SqlCapacities]
    var sql_budget: Optional[SqlSegmentBudget]
    var identity_cap: Optional[IdentityCapacity]
    var identity_budget: Optional[IdentitySegmentBudget]
    var web_cap: Optional[WebCapacities]
    var web_budget: Optional[WebSegmentBudget]
    var cache_limits: Optional[CacheLimits]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerSegmentPlan.audit_capture()
        AsgiTokioConfig.audit_capture()
        AsgiHostCapacities.audit_capture()
        HostPolicy.audit_capture()
        AsgiRustSegmentBudget.audit_capture()
        CacheLimits.audit_capture()

    def __init__(
        out self,
        total_root_bytes: Int,
        root_alignment: Int,
        segment_plan: MerSegmentPlan,
        tokio_config: AsgiTokioConfig,
        host_capacities: AsgiHostCapacities,
        host_policy: HostPolicy,
        asgi_rust_budget: AsgiRustSegmentBudget,
        max_response_headers: Int,
        max_problem_bytes: Int,
        max_render_bytes: Int,
        var tracing_cap: Optional[TracingCapacity] = None,
        var tracing_budget: Optional[TracingSegmentBudget] = None,
        var otel_cap: Optional[OtelCapacity] = None,
        var otel_limits: Optional[OtelExportLimits] = None,
        var otel_budget: Optional[OtelSegmentBudget] = None,
        var sql_cap: Optional[SqlCapacities] = None,
        var sql_budget: Optional[SqlSegmentBudget] = None,
        var identity_cap: Optional[IdentityCapacity] = None,
        var identity_budget: Optional[IdentitySegmentBudget] = None,
        var web_cap: Optional[WebCapacities] = None,
        var web_budget: Optional[WebSegmentBudget] = None,
        var cache_limits: Optional[CacheLimits] = None,
    ):
        self.total_root_bytes = total_root_bytes
        self.root_alignment = root_alignment
        self.segment_plan = segment_plan
        self.tokio_config = tokio_config
        self.host_capacities = host_capacities
        self.host_policy = host_policy
        self.asgi_rust_budget = asgi_rust_budget
        self.max_response_headers = max_response_headers
        self.max_problem_bytes = max_problem_bytes
        self.max_render_bytes = max_render_bytes
        self.tracing_cap = tracing_cap^
        self.tracing_budget = tracing_budget^
        self.otel_cap = otel_cap^
        self.otel_limits = otel_limits^
        self.otel_budget = otel_budget^
        self.sql_cap = sql_cap^
        self.sql_budget = sql_budget^
        self.identity_cap = identity_cap^
        self.identity_budget = identity_budget^
        self.web_cap = web_cap^
        self.web_budget = web_budget^
        self.cache_limits = cache_limits^


# ---------------------------------------------------------------------------
# 5. Unified Feature-Gated `ServerLimits[Cfg, ...]`
# ---------------------------------------------------------------------------


struct ServerLimits[
    Cfg: MerConfigSpec,
    memory: Int = 0,
    server_pct: Int = 0,
    app_pct: Int = 0,
    driver_pct: Int = 0,
    payload_pct: Int = 0,
    cleanup_pct: Int = 0,
    control_pct: Int = 0,
    tracing_pct: Int = 0,
    otel_pct: Int = 0,
    sql_pct: Int = 0,
    identity_pct: Int = 0,
    web_pct: Int = 0,
    cache_pct: Int = 0,
    process_alloc_pct: Int = 0,
    E: Movable & Deinitable = NoneType,
    root_alignment: Int = CACHE_LINE_ALIGNMENT,
](Movable, UnsafeAuditedCapture):
    """Unified compile-time feature-gated server limits and single-budget percentage split.

    Disabled extensions and disabled WebSockets collapse to `NoneType` (0 bytes) and
    fail compilation if either their `*_pct` or their `*Limits` argument is supplied.
    Enabled features fail compilation if either their `*_pct` or their `*Limits` argument
    is omitted. Active percentages must sum to exactly `100`.
    """

    comptime TracingField: Movable & Deinitable = (
        TracingLimits if ext_needs_tracing_seg(
            Self.Cfg.ExtensionsMask
        ) else NoneType
    )
    comptime OtelField: Movable & Deinitable = (
        OtelLimits if ext_needs_otel_seg(Self.Cfg.ExtensionsMask) else NoneType
    )
    comptime SqlField: Movable & Deinitable = (
        SqlLimits if ext_needs_sql_seg(Self.Cfg.ExtensionsMask) else NoneType
    )
    comptime IdentityField: Movable & Deinitable = (
        IdentityLimits if ext_needs_identity_seg(
            Self.Cfg.ExtensionsMask
        ) else NoneType
    )
    comptime WebField: Movable & Deinitable = (
        WebSecurityLimits if ext_needs_web_seg(
            Self.Cfg.ExtensionsMask
        ) else NoneType
    )
    comptime CacheField: Movable & Deinitable = (
        CacheLimits if ext_needs_cache_seg(
            Self.Cfg.ExtensionsMask
        ) else NoneType
    )
    comptime WsField: Movable & Deinitable = (
        WsLimits if cfg_has_websockets[Self.Cfg]() else NoneType
    )

    # Consumer total memory budget (compile-time `Self.memory` or runtime `memory_bytes`)
    var _total_bytes: Int

    # Core required workload limits
    var max_concurrency: Int
    var max_response_headers: Int
    var drain_timeout_ms: Int

    # Optional power-user overrides (0 -> protocol/structural derivation, never magic clamps)
    var max_connections: Int
    var workers: Int
    var max_request_body_bytes: Int
    var max_response_header_bytes: Int
    var max_render_bytes: Int
    var max_problem_bytes: Int
    var idle_timeout_ms: Int
    var header_timeout_ms: Int
    var max_queue: Int
    var queue_wait_ms: Int
    var protocols: UInt8
    var extra_driver_slots_per_request: Int
    var extra_cleanup_slots_per_request: Int
    var diag_entries: Int
    var diag_messages: Int
    var diag_bytes_per_message: Int
    var diag_snapshots: Int

    # Conditional feature-gated domain limits (`NoneType` == 0 bytes when disabled)
    var tracing: Self.TracingField
    var otel: Self.OtelField
    var sql: Self.SqlField
    var identity: Self.IdentityField
    var web: Self.WebField
    var cache: Self.CacheField
    var ws: Self.WsField

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__[
        MemArg: Movable & Deinitable = NoneType,
        SqlArg: Movable & Deinitable = NoneType,
        IdentityArg: Movable & Deinitable = NoneType,
        OtelArg: Movable & Deinitable = NoneType,
        TracingArg: Movable & Deinitable = NoneType,
        WebArg: Movable & Deinitable = NoneType,
        CacheArg: Movable & Deinitable = NoneType,
        WsArg: Movable & Deinitable = NoneType,
    ](
        out self,
        *,
        max_concurrency: Int,
        max_response_headers: Int,
        drain_timeout_ms: Int,
        var memory_bytes: MemArg = rebind_var[MemArg](NoneType()),
        max_connections: Int = 0,
        workers: Int = 0,
        max_request_body_bytes: Int = 0,
        max_response_header_bytes: Int = 0,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
        idle_timeout_ms: Int = 0,
        header_timeout_ms: Int = 0,
        max_queue: Int = 0,
        queue_wait_ms: Int = 0,
        protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        extra_driver_slots_per_request: Int = 0,
        extra_cleanup_slots_per_request: Int = 0,
        diag_entries: Int = 0,
        diag_messages: Int = 0,
        diag_bytes_per_message: Int = 0,
        diag_snapshots: Int = 0,
        var sql: SqlArg = rebind_var[SqlArg](NoneType()),
        var identity: IdentityArg = rebind_var[IdentityArg](NoneType()),
        var otel: OtelArg = rebind_var[OtelArg](NoneType()),
        var tracing: TracingArg = rebind_var[TracingArg](NoneType()),
        var web: WebArg = rebind_var[WebArg](NoneType()),
        var cache: CacheArg = rebind_var[CacheArg](NoneType()),
        var ws: WsArg = rebind_var[WsArg](NoneType()),
    ):
        # 1. Extension dependency graph & root alignment validation.
        validate_extension_dependencies[Self.Cfg.ExtensionsMask]()
        comptime assert (
            _is_pow2(Self.root_alignment)
            and Self.root_alignment >= CACHE_LINE_ALIGNMENT
        ), (
            "ServerLimits: root_alignment must be a power of two >="
            " CACHE_LINE_ALIGNMENT"
        )

        # 2. Every percentage in 0..=100 (Negative Proof #21).
        comptime assert (
            Self.server_pct >= 0
            and Self.server_pct <= 100
            and Self.app_pct >= 0
            and Self.app_pct <= 100
            and Self.driver_pct >= 0
            and Self.driver_pct <= 100
            and Self.payload_pct >= 0
            and Self.payload_pct <= 100
            and Self.cleanup_pct >= 0
            and Self.cleanup_pct <= 100
            and Self.control_pct >= 0
            and Self.control_pct <= 100
            and Self.tracing_pct >= 0
            and Self.tracing_pct <= 100
            and Self.otel_pct >= 0
            and Self.otel_pct <= 100
            and Self.sql_pct >= 0
            and Self.sql_pct <= 100
            and Self.identity_pct >= 0
            and Self.identity_pct <= 100
            and Self.web_pct >= 0
            and Self.web_pct <= 100
            and Self.cache_pct >= 0
            and Self.cache_pct <= 100
            and Self.process_alloc_pct >= 0
            and Self.process_alloc_pct <= 100
        ), "ServerLimits: every region percentage must be in 0..=100"

        # 3. Core ASGI Rust host required.
        comptime assert (
            Self.server_pct > 0
        ), "ServerLimits: server_pct must be > 0"

        # 4. Coarse `app_pct` vs fine-grained Mojo splits mutual exclusion & completeness (#22).
        comptime has_coarse_app = Self.app_pct > 0
        comptime has_any_fine_app = (
            Self.driver_pct > 0
            or Self.payload_pct > 0
            or Self.cleanup_pct > 0
            or Self.control_pct > 0
        )
        comptime has_all_fine_app = (
            Self.driver_pct > 0
            and Self.payload_pct > 0
            and Self.cleanup_pct > 0
            and Self.control_pct > 0
        )
        comptime assert not (has_coarse_app and has_any_fine_app), (
            "ServerLimits: cannot mix app_pct with fine-grained"
            " driver_pct/payload_pct/cleanup_pct/control_pct"
        )
        comptime assert has_coarse_app or has_all_fine_app, (
            "ServerLimits: must specify either app_pct > 0 or all four of"
            " driver_pct, payload_pct, cleanup_pct, control_pct > 0"
        )

        # 5. Feature-gated `%` + `*Limits` type gates for all 6 optional segments (#23–#26).
        comptime if ext_needs_tracing_seg(Self.Cfg.ExtensionsMask):
            comptime assert Self.tracing_pct > 0, (
                "ServerLimits: tracing_pct must be > 0 because mer_tracing is"
                " enabled"
            )
            comptime assert TracingArg == TracingLimits, (
                "ServerLimits: tracing=TracingLimits(...) is required because"
                " mer_tracing is enabled"
            )
            self.tracing = rebind_var[Self.TracingField](tracing^)
        else:
            comptime assert Self.tracing_pct == 0, (
                "ServerLimits: tracing_pct must be 0 because mer_tracing is"
                " not enabled"
            )
            comptime assert TracingArg == NoneType, (
                "ServerLimits: tracing= must not be passed because mer_tracing"
                " is not enabled"
            )
            self.tracing = rebind_var[Self.TracingField](tracing^)

        comptime if ext_needs_otel_seg(Self.Cfg.ExtensionsMask):
            comptime assert (
                Self.otel_pct > 0
            ), "ServerLimits: otel_pct must be > 0 because mer_otel is enabled"
            comptime assert OtelArg == OtelLimits, (
                "ServerLimits: otel=OtelLimits(...) is required because"
                " mer_otel is enabled"
            )
            self.otel = rebind_var[Self.OtelField](otel^)
        else:
            comptime assert Self.otel_pct == 0, (
                "ServerLimits: otel_pct must be 0 because mer_otel is not"
                " enabled"
            )
            comptime assert OtelArg == NoneType, (
                "ServerLimits: otel= must not be passed because mer_otel is"
                " not enabled"
            )
            self.otel = rebind_var[Self.OtelField](otel^)

        comptime if ext_needs_sql_seg(Self.Cfg.ExtensionsMask):
            comptime assert (
                Self.sql_pct > 0
            ), "ServerLimits: sql_pct must be > 0 because mer_sql is enabled"
            comptime assert SqlArg == SqlLimits, (
                "ServerLimits: sql=SqlLimits(...) is required because mer_sql"
                " is enabled"
            )
            self.sql = rebind_var[Self.SqlField](sql^)
        else:
            comptime assert (
                Self.sql_pct == 0
            ), "ServerLimits: sql_pct must be 0 because mer_sql is not enabled"
            comptime assert SqlArg == NoneType, (
                "ServerLimits: sql= must not be passed because mer_sql is not"
                " enabled"
            )
            self.sql = rebind_var[Self.SqlField](sql^)

        comptime if ext_needs_identity_seg(Self.Cfg.ExtensionsMask):
            comptime assert Self.identity_pct > 0, (
                "ServerLimits: identity_pct must be > 0 because mer_identity"
                " is enabled"
            )
            comptime assert IdentityArg == IdentityLimits, (
                "ServerLimits: identity=IdentityLimits(...) is required"
                " because mer_identity is enabled"
            )
            self.identity = rebind_var[Self.IdentityField](identity^)
        else:
            comptime assert Self.identity_pct == 0, (
                "ServerLimits: identity_pct must be 0 because mer_identity is"
                " not enabled"
            )
            comptime assert IdentityArg == NoneType, (
                "ServerLimits: identity= must not be passed because"
                " mer_identity is not enabled"
            )
            self.identity = rebind_var[Self.IdentityField](identity^)

        comptime if ext_needs_web_seg(Self.Cfg.ExtensionsMask):
            comptime assert Self.web_pct > 0, (
                "ServerLimits: web_pct must be > 0 because web/prometheus"
                " extension is enabled"
            )
            comptime assert WebArg == WebSecurityLimits, (
                "ServerLimits: web=WebSecurityLimits(...) is required because"
                " web/prometheus extension is enabled"
            )
            self.web = rebind_var[Self.WebField](web^)
        else:
            comptime assert Self.web_pct == 0, (
                "ServerLimits: web_pct must be 0 because web/prometheus"
                " extensions are not enabled"
            )
            comptime assert WebArg == NoneType, (
                "ServerLimits: web= must not be passed because web/prometheus"
                " extensions are not enabled"
            )
            self.web = rebind_var[Self.WebField](web^)

        comptime if ext_needs_cache_seg(Self.Cfg.ExtensionsMask):
            comptime assert Self.cache_pct > 0, (
                "ServerLimits: cache_pct must be > 0 because a cache-segment"
                " extension is enabled"
            )
            comptime assert CacheArg == CacheLimits, (
                "ServerLimits: cache=CacheLimits(...) is required because a"
                " cache-segment extension is enabled"
            )
            self.cache = rebind_var[Self.CacheField](cache^)
        else:
            comptime assert Self.cache_pct == 0, (
                "ServerLimits: cache_pct must be 0 because no cache-segment"
                " extension is enabled"
            )
            comptime assert CacheArg == NoneType, (
                "ServerLimits: cache= must not be passed because no"
                " cache-segment extension is enabled"
            )
            self.cache = rebind_var[Self.CacheField](cache^)

        # 6. Feature-gated WebSocket limits (#27–#28).
        comptime if cfg_has_websockets[Self.Cfg]():
            comptime assert WsArg == WsLimits, (
                "ServerLimits: ws=WsLimits(...) is required because Cfg"
                " registers WebSocket views"
            )
            self.ws = rebind_var[Self.WsField](ws^)
        else:
            comptime assert WsArg == NoneType, (
                "ServerLimits: ws= must not be passed because Cfg registers no"
                " WebSocket views"
            )
            self.ws = rebind_var[Self.WsField](ws^)

        # 7. Exact sum == 100 (#19–#20).
        comptime total_pct = (
            Self.server_pct
            + Self.app_pct
            + Self.driver_pct
            + Self.payload_pct
            + Self.cleanup_pct
            + Self.control_pct
            + Self.tracing_pct
            + Self.otel_pct
            + Self.sql_pct
            + Self.identity_pct
            + Self.web_pct
            + Self.cache_pct
            + Self.process_alloc_pct
        )
        comptime assert (
            total_pct == 100
        ), "ServerLimits: active region percentages must sum to exactly 100"

        # 8. Static `memory=` vs runtime `memory_bytes=` mutual exclusion (#29).
        comptime assert Self.memory >= 0, "ServerLimits: memory must be >= 0"
        comptime if Self.memory > 0:
            comptime assert MemArg == NoneType, (
                "ServerLimits: cannot pass runtime memory_bytes= when"
                " compile-time memory= is set"
            )
            _ = memory_bytes^
            self._total_bytes = Self.memory
        else:
            comptime assert MemArg == Int, (
                "ServerLimits: must specify either compile-time memory= (> 0)"
                " or runtime memory_bytes= (Int)"
            )
            self._total_bytes = rebind_var[Int](memory_bytes^)

        # 9. Native alignment gates evaluated live at `mojo build` `comptime` via `mandrill_comptime`.
        comptime asgi_base_demand = comptime_query_asgi_demand[
            _comptime_base_tokio(),
            _comptime_base_host_caps[cfg_has_websockets[Self.Cfg]()](),
        ]()
        comptime assert (
            Self.root_alignment >= asgi_base_demand.required_align
        ), "ServerLimits: root_alignment is below required ASGI server alignment"
        comptime if ext_needs_tracing_seg(Self.Cfg.ExtensionsMask):
            comptime tr_base_align = comptime_query_tracing_demand[
                _comptime_base_tracing_cap()
            ]().required_alignment
            comptime assert (
                Self.root_alignment >= tr_base_align
            ), "ServerLimits: root_alignment is below required tracing alignment"
        comptime if ext_needs_otel_seg(Self.Cfg.ExtensionsMask):
            comptime ot_base_align = comptime_query_otel_demand[
                _comptime_base_otel_cap()
            ]().required_alignment
            comptime assert (
                Self.root_alignment >= ot_base_align
            ), "ServerLimits: root_alignment is below required OTel alignment"
        comptime if ext_needs_sql_seg(Self.Cfg.ExtensionsMask):
            comptime sq_base_align = comptime_query_sql_demand[
                _comptime_base_sql_cap()
            ]().required_align
            comptime assert (
                Self.root_alignment >= sq_base_align
            ), "ServerLimits: root_alignment is below required SQL alignment"
        comptime if ext_needs_identity_seg(Self.Cfg.ExtensionsMask):
            comptime id_base_align = comptime_query_identity_demand[
                _comptime_base_identity_cap()
            ]().required_align
            comptime assert (
                Self.root_alignment >= id_base_align
            ), "ServerLimits: root_alignment is below required Identity alignment"
        comptime if ext_needs_web_seg(Self.Cfg.ExtensionsMask):
            comptime wb_base_align = comptime_query_web_demand[
                _comptime_base_web_cap()
            ]().required_alignment
            comptime assert (
                Self.root_alignment >= wb_base_align
            ), "ServerLimits: root_alignment is below required Web alignment"

        # 10. Static `memory > 0` compile-time Mojo & probed Rust floor proofs (#30–#31).
        comptime if Self.memory > 0:
            comptime root_hdr = _comptime_prepared_storage_bytes(
                0, 0, Self.root_alignment
            )
            comptime single_hdr = (
                _comptime_prepared_storage_bytes(
                    1, Self.root_alignment, Self.root_alignment
                )
                - Self.root_alignment
            )
            comptime assert (
                root_hdr > 0 and single_hdr > 0 and Self.memory > root_hdr
            ), (
                "ServerLimits: memory is too small to hold root MemoryPlan"
                " control header"
            )
            comptime usable = Self.memory - root_hdr

            # Server Rust slice floor
            comptime srv_raw = _pct_slice_bytes(
                usable, Self.server_pct, Self.root_alignment
            )
            comptime srv_bytes = srv_raw - single_hdr
            comptime assert srv_bytes > 0, (
                "ServerLimits: server_pct slice is too small for"
                " MerAsgiRustSeg partition header"
            )

            # Mojo core slot layouts & minimum structural slot floors (#30)
            comptime base_drv_layout = _cfg_base_driver_layout[
                Self.Cfg, Self.E
            ]()
            comptime base_cln_layout = _cfg_base_cleanup_layout[
                Self.Cfg, Self.E
            ]()
            comptime ctrl_layout = _cfg_control_slot_layout[Self.Cfg]()
            comptime assert (
                base_drv_layout.alignment() <= Self.root_alignment
            ), (
                "ServerLimits: root_alignment is smaller than MerAsgiDriverSeg"
                " slot alignment"
            )
            comptime assert (
                base_cln_layout.alignment() <= Self.root_alignment
            ), (
                "ServerLimits: root_alignment is smaller than MerAsgiCleanupSeg"
                " slot alignment"
            )
            comptime assert ctrl_layout.alignment() <= Self.root_alignment, (
                "ServerLimits: root_alignment is smaller than MerControlSeg"
                " slot alignment"
            )
            comptime min_drv_slot_bytes = _align_up(
                base_drv_layout.size(), Self.root_alignment
            )
            comptime min_cln_slot_bytes = _align_up(
                _max_int(base_cln_layout.size(), min_drv_slot_bytes),
                Self.root_alignment,
            )
            comptime ctrl_slot_bytes = _align_up(
                ctrl_layout.size(), Self.root_alignment
            )
            # Host structural slots + minimum 1 concurrent `MerRequestState` slot.
            comptime ctrl_slots = cfg_structural_control_slots[Self.Cfg]() + 1
            comptime min_ws = 1 if cfg_has_websockets[Self.Cfg]() else 0
            comptime min_slots_pair = AsgiMojoDemand.min_slots_comptime(
                1,
                min_ws,
                MER_STRUCTURAL_DRIVER_SLOTS_PER_INV,
                MER_STRUCTURAL_CLEANUP_SLOTS_PER_INV,
                True,
            )
            comptime min_drv_slots = min_slots_pair[0]
            comptime min_cln_slots = min_slots_pair[1]
            comptime min_ctrl_charge = _comptime_prepared_storage_bytes(
                ctrl_slots, ctrl_slot_bytes, Self.root_alignment
            )
            comptime min_drv_charge = _comptime_prepared_storage_bytes(
                min_drv_slots, min_drv_slot_bytes, Self.root_alignment
            )
            comptime min_cln_charge = _comptime_prepared_storage_bytes(
                min_cln_slots, min_cln_slot_bytes, Self.root_alignment
            )

            comptime if has_coarse_app:
                comptime app_slice = _pct_slice_bytes(
                    usable, Self.app_pct, Self.root_alignment
                )
                comptime fixed_mojo = (
                    min_ctrl_charge + min_drv_charge + min_cln_charge
                )
                comptime assert (
                    min_ctrl_charge > 0
                    and min_drv_charge > 0
                    and min_cln_charge > 0
                    and app_slice > fixed_mojo
                ), (
                    "ServerLimits: app_pct slice is below minimum Mojo"
                    " MerControlSeg + MerAsgiDriverSeg + MerAsgiCleanupSeg +"
                    " MerAsgiPayloadSeg layout floor"
                )
                comptime pay_slice = app_slice - fixed_mojo
                comptime pay_cell = optimal_region_cell_bytes(
                    pay_slice,
                    MER_PAYLOAD_CONCURRENT_ALLOCS_PER_REQ,
                    Self.root_alignment,
                )
                comptime pay_slots = max_slots_fitting_bytes(
                    pay_slice, pay_cell, Self.root_alignment
                )
                comptime assert pay_slots >= 1, (
                    "ServerLimits: remaining MerAsgiPayloadSeg slice cannot fit"
                    " even 1 optimal cell"
                )
            else:
                comptime drv_slice = _pct_slice_bytes(
                    usable, Self.driver_pct, Self.root_alignment
                )
                comptime cln_slice = _pct_slice_bytes(
                    usable, Self.cleanup_pct, Self.root_alignment
                )
                comptime ctrl_slice = _pct_slice_bytes(
                    usable, Self.control_pct, Self.root_alignment
                )
                comptime pay_slice = _pct_slice_bytes(
                    usable, Self.payload_pct, Self.root_alignment
                )
                comptime assert (
                    max_slots_fitting_bytes(
                        drv_slice, min_drv_slot_bytes, Self.root_alignment
                    )
                    >= min_drv_slots
                ), (
                    "ServerLimits: driver_pct slice is below minimum"
                    " MerAsgiDriverSeg slot floor"
                )
                comptime assert (
                    max_slots_fitting_bytes(
                        cln_slice, min_cln_slot_bytes, Self.root_alignment
                    )
                    >= min_cln_slots
                ), (
                    "ServerLimits: cleanup_pct slice is below minimum"
                    " MerAsgiCleanupSeg slot floor"
                )
                comptime assert (
                    max_slots_fitting_bytes(
                        ctrl_slice, ctrl_slot_bytes, Self.root_alignment
                    )
                    >= ctrl_slots
                ), (
                    "ServerLimits: control_pct slice is below minimum"
                    " MerControlSeg structural slot floor"
                )
                comptime pay_cell = optimal_region_cell_bytes(
                    pay_slice,
                    MER_PAYLOAD_CONCURRENT_ALLOCS_PER_REQ,
                    Self.root_alignment,
                )
                comptime assert (
                    max_slots_fitting_bytes(
                        pay_slice, pay_cell, Self.root_alignment
                    )
                    >= 1
                ), (
                    "ServerLimits: payload_pct slice cannot fit even 1 optimal"
                    " cell"
                )

            # Active extension non-empty partition checks
            comptime if ext_needs_tracing_seg(Self.Cfg.ExtensionsMask):
                comptime tr_bytes = (
                    _pct_slice_bytes(
                        usable, Self.tracing_pct, Self.root_alignment
                    )
                    - single_hdr
                )
                comptime assert tr_bytes > 0, (
                    "ServerLimits: tracing_pct slice is too small for"
                    " MerTracingSeg header"
                )
            comptime if ext_needs_otel_seg(Self.Cfg.ExtensionsMask):
                comptime ot_bytes = (
                    _pct_slice_bytes(usable, Self.otel_pct, Self.root_alignment)
                    - single_hdr
                )
                comptime assert ot_bytes > 0, (
                    "ServerLimits: otel_pct slice is too small for MerOtelSeg"
                    " header"
                )
            comptime if ext_needs_sql_seg(Self.Cfg.ExtensionsMask):
                comptime sq_bytes = (
                    _pct_slice_bytes(usable, Self.sql_pct, Self.root_alignment)
                    - single_hdr
                )
                comptime assert sq_bytes > 0, (
                    "ServerLimits: sql_pct slice is too small for MerSqlSeg"
                    " header"
                )
            comptime if ext_needs_identity_seg(Self.Cfg.ExtensionsMask):
                comptime id_bytes = (
                    _pct_slice_bytes(
                        usable, Self.identity_pct, Self.root_alignment
                    )
                    - single_hdr
                )
                comptime assert id_bytes > 0, (
                    "ServerLimits: identity_pct slice is too small for"
                    " MerIdentitySeg header"
                )
            comptime if ext_needs_web_seg(Self.Cfg.ExtensionsMask):
                comptime wb_bytes = (
                    _pct_slice_bytes(usable, Self.web_pct, Self.root_alignment)
                    - single_hdr
                )
                comptime assert wb_bytes > 0, (
                    "ServerLimits: web_pct slice is too small for MerWebSeg"
                    " header"
                )
            comptime if ext_needs_cache_seg(Self.Cfg.ExtensionsMask):
                comptime cache_slice = _pct_slice_bytes(
                    usable, Self.cache_pct, Self.root_alignment
                )
                comptime cache_cell = optimal_region_cell_bytes(
                    cache_slice, 1, Self.root_alignment
                )
                comptime assert (
                    max_slots_fitting_bytes(
                        cache_slice, cache_cell, Self.root_alignment
                    )
                    >= 1
                ), (
                    "ServerLimits: cache_pct slice cannot fit even 1 optimal"
                    " cell in MerCacheSeg"
                )
            comptime if Self.process_alloc_pct > 0:
                comptime proc_raw = _pct_slice_bytes(
                    usable, Self.process_alloc_pct, Self.root_alignment
                )
                comptime proc_ctrl_charge = _comptime_prepared_storage_bytes(
                    1, _PROCESS_ALLOC_CTRL_SLOT_BYTES, Self.root_alignment
                )
                comptime assert (
                    proc_ctrl_charge > 0
                    and proc_raw > proc_ctrl_charge + single_hdr
                ), (
                    "ServerLimits: process_alloc_pct slice is too small for"
                    " MerProcessAllocSeg + MerProcessAllocCtrlSeg"
                )

            # Live Rust baseline floors evaluated at `mojo build` `comptime` (#31).
            comptime assert srv_bytes >= asgi_base_demand.min_total_bytes, (
                "ServerLimits: server_pct slice is below minimum ASGI Rust"
                " baseline demand floor"
            )
            comptime if ext_needs_tracing_seg(Self.Cfg.ExtensionsMask):
                comptime tr_base_bytes = comptime_query_tracing_demand[
                    _comptime_base_tracing_cap()
                ]().min_total_bytes
                comptime assert (
                    _pct_slice_bytes(
                        usable, Self.tracing_pct, Self.root_alignment
                    )
                    - single_hdr
                    >= tr_base_bytes
                ), (
                    "ServerLimits: tracing_pct slice is below minimum"
                    " tracing baseline demand floor"
                )
            comptime if ext_needs_otel_seg(Self.Cfg.ExtensionsMask):
                comptime ot_base_bytes = comptime_query_otel_demand[
                    _comptime_base_otel_cap()
                ]().min_total_bytes
                comptime assert (
                    _pct_slice_bytes(
                        usable, Self.otel_pct, Self.root_alignment
                    )
                    - single_hdr
                    >= ot_base_bytes
                ), (
                    "ServerLimits: otel_pct slice is below minimum OTel"
                    " baseline demand floor"
                )
            comptime if ext_needs_sql_seg(Self.Cfg.ExtensionsMask):
                comptime sq_base_bytes = comptime_query_sql_demand[
                    _comptime_base_sql_cap()
                ]().min_total_bytes
                comptime assert (
                    _pct_slice_bytes(
                        usable, Self.sql_pct, Self.root_alignment
                    )
                    - single_hdr
                    >= sq_base_bytes
                ), (
                    "ServerLimits: sql_pct slice is below minimum SQL"
                    " baseline demand floor"
                )
            comptime if ext_needs_identity_seg(Self.Cfg.ExtensionsMask):
                comptime id_base_bytes = comptime_query_identity_demand[
                    _comptime_base_identity_cap()
                ]().min_total_bytes
                comptime assert (
                    _pct_slice_bytes(
                        usable, Self.identity_pct, Self.root_alignment
                    )
                    - single_hdr
                    >= id_base_bytes
                ), (
                    "ServerLimits: identity_pct slice is below minimum"
                    " Identity baseline demand floor"
                )
            comptime if ext_needs_web_seg(Self.Cfg.ExtensionsMask):
                comptime wb_base_bytes = comptime_query_web_demand[
                    _comptime_base_web_cap()
                ]().min_total_bytes
                comptime assert (
                    _pct_slice_bytes(
                        usable, Self.web_pct, Self.root_alignment
                    )
                    - single_hdr
                    >= wb_base_bytes
                ), (
                    "ServerLimits: web_pct slice is below minimum Web"
                    " baseline demand floor"
                )

        # Store runtime scalar fields.
        self.max_concurrency = max_concurrency
        self.max_response_headers = max_response_headers
        self.drain_timeout_ms = drain_timeout_ms
        self.max_connections = max_connections
        self.workers = workers
        self.max_request_body_bytes = max_request_body_bytes
        self.max_response_header_bytes = max_response_header_bytes
        self.max_render_bytes = max_render_bytes
        self.max_problem_bytes = max_problem_bytes
        self.idle_timeout_ms = idle_timeout_ms
        self.header_timeout_ms = header_timeout_ms
        self.max_queue = max_queue
        self.queue_wait_ms = queue_wait_ms
        self.protocols = protocols
        self.extra_driver_slots_per_request = extra_driver_slots_per_request
        self.extra_cleanup_slots_per_request = extra_cleanup_slots_per_request
        self.diag_entries = diag_entries
        self.diag_messages = diag_messages
        self.diag_bytes_per_message = diag_bytes_per_message
        self.diag_snapshots = diag_snapshots

    # -----------------------------------------------------------------------
    # Typed Read-Only Accessors for Downstream Server Lifecycle (`mer.server`)
    # -----------------------------------------------------------------------

    def total_memory_bytes(self) -> Int:
        """Return the consumer's total root memory budget in bytes."""
        return self._total_bytes

    def tracing_limits(
        ref self,
    ) -> ref[self] TracingLimits where (
        Self.Cfg.ExtensionsMask & MER_EXT_TRACING
    ) != 0:
        return _rebind_limits_ref[TracingLimits, origin_of(self)](self.tracing)

    def otel_limits(
        ref self,
    ) -> ref[self] OtelLimits where (
        Self.Cfg.ExtensionsMask & MER_EXT_OTEL
    ) != 0:
        return _rebind_limits_ref[OtelLimits, origin_of(self)](self.otel)

    def sql_limits(
        ref self,
    ) -> ref[self] SqlLimits where (Self.Cfg.ExtensionsMask & MER_EXT_SQL) != 0:
        return _rebind_limits_ref[SqlLimits, origin_of(self)](self.sql)

    def identity_limits(
        ref self,
    ) -> ref[self] IdentityLimits where (
        Self.Cfg.ExtensionsMask & MER_EXT_IDENTITY
    ) != 0:
        return _rebind_limits_ref[IdentityLimits, origin_of(self)](
            self.identity
        )

    def web_limits(
        ref self,
    ) -> ref[self] WebSecurityLimits where (
        Self.Cfg.ExtensionsMask & MER_WEB_SEG_MASK
    ) != 0:
        return _rebind_limits_ref[WebSecurityLimits, origin_of(self)](self.web)

    def cache_limits(
        ref self,
    ) -> ref[self] CacheLimits where (
        Self.Cfg.ExtensionsMask & MER_CACHE_SEG_MASK
    ) != 0:
        return _rebind_limits_ref[CacheLimits, origin_of(self)](self.cache)

    def ws_limits(
        ref self,
    ) -> ref[self] WsLimits where cfg_has_websockets[Self.Cfg]():
        return _rebind_limits_ref[WsLimits, origin_of(self)](self.ws)

    @staticmethod
    def assert_comptime_asgi_demand[
        tokio_cfg: AsgiTokioConfig,
        host_caps: AsgiHostCapacities,
    ]():
        """Prove at `mojo build` `comptime` that `Self.memory * Self.server_pct / 100`
        meets the exact Rust ASGI demand for `(tokio_cfg, host_caps)` (Negative Proof #75).
        """
        comptime assert (
            Self.memory > 0
        ), "assert_comptime_asgi_demand requires compile-time memory > 0"
        comptime root_hdr = _comptime_prepared_storage_bytes(
            0, 0, Self.root_alignment
        )
        comptime single_hdr = (
            _comptime_prepared_storage_bytes(
                1, Self.root_alignment, Self.root_alignment
            )
            - Self.root_alignment
        )
        comptime usable = Self.memory - root_hdr
        comptime srv_bytes = (
            _pct_slice_bytes(usable, Self.server_pct, Self.root_alignment)
            - single_hdr
        )
        comptime demand = comptime_query_asgi_demand[tokio_cfg, host_caps]()
        comptime assert (
            Self.root_alignment >= demand.required_align
        ), "ServerLimits: root_alignment below exact ASGI required alignment"
        comptime assert srv_bytes >= demand.min_total_bytes, (
            "ServerLimits: server_pct slice is below exact ASGI Rust demand"
            " for consumer capacities"
        )

    @staticmethod
    def assert_comptime_sql_demand[cap: SqlCapacities]():
        """Prove at `mojo build` `comptime` that `Self.sql_pct` meets exact SQL demand."""
        comptime assert (
            Self.memory > 0
        ), "assert_comptime_sql_demand requires compile-time memory > 0"
        comptime assert ext_needs_sql_seg(
            Self.Cfg.ExtensionsMask
        ), "assert_comptime_sql_demand requires MER_EXT_SQL"
        comptime root_hdr = _comptime_prepared_storage_bytes(
            0, 0, Self.root_alignment
        )
        comptime single_hdr = (
            _comptime_prepared_storage_bytes(
                1, Self.root_alignment, Self.root_alignment
            )
            - Self.root_alignment
        )
        comptime usable = Self.memory - root_hdr
        comptime sq_bytes = (
            _pct_slice_bytes(usable, Self.sql_pct, Self.root_alignment)
            - single_hdr
        )
        comptime demand = comptime_query_sql_demand[cap]()
        comptime assert (
            Self.root_alignment >= demand.required_align
        ), "ServerLimits: root_alignment below exact SQL required alignment"
        comptime assert sq_bytes >= demand.min_total_bytes, (
            "ServerLimits: sql_pct slice is below exact SQL Rust demand for"
            " consumer capacities"
        )

    @staticmethod
    def assert_comptime_identity_demand[cap: IdentityCapacity]():
        """Prove at `mojo build` `comptime` that `Self.identity_pct` meets exact Identity demand."""
        comptime assert (
            Self.memory > 0
        ), "assert_comptime_identity_demand requires compile-time memory > 0"
        comptime assert ext_needs_identity_seg(
            Self.Cfg.ExtensionsMask
        ), "assert_comptime_identity_demand requires MER_EXT_IDENTITY"
        comptime root_hdr = _comptime_prepared_storage_bytes(
            0, 0, Self.root_alignment
        )
        comptime single_hdr = (
            _comptime_prepared_storage_bytes(
                1, Self.root_alignment, Self.root_alignment
            )
            - Self.root_alignment
        )
        comptime usable = Self.memory - root_hdr
        comptime id_bytes = (
            _pct_slice_bytes(usable, Self.identity_pct, Self.root_alignment)
            - single_hdr
        )
        comptime demand = comptime_query_identity_demand[cap]()
        comptime assert (
            Self.root_alignment >= demand.required_align
        ), "ServerLimits: root_alignment below exact Identity required alignment"
        comptime assert id_bytes >= demand.min_total_bytes, (
            "ServerLimits: identity_pct slice is below exact Identity Rust"
            " demand for consumer capacities"
        )

    # -----------------------------------------------------------------------
    # Strict Zero-Clamp Runtime Plan Resolution (`resolve_plan`)
    # -----------------------------------------------------------------------

    def resolve_plan[
        MaxHeaders: Int = 64
    ](self) raises MerBudgetError -> MerResolvedPlan:
        """Validate all runtime bounds, query exact Rust bridge demands, and derive `MerResolvedPlan`.

        Performs zero silent clamps and guarantees `required_root_bytes[Ext](segment_plan) <= total_root_bytes`.
        `MaxHeaders` matches the compile-time `HeaderBuf[MaxHeaders]` width used by `make_server`.
        """
        comptime assert MaxHeaders >= 1, "MaxHeaders must be >= 1"
        # 1. Strict core runtime field validation.
        if self._total_bytes <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("total memory budget must be > 0"),
                StaticString("root"),
            )
        var conc_u32 = _check_positive_u32_range(
            self.max_concurrency,
            StaticString("max_concurrency must be in 1..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var hdr_fields_u32 = _check_positive_u32_range(
            self.max_response_headers,
            StaticString("max_response_headers must be in 1..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var drain_ms_u32 = _check_positive_u32_range(
            self.drain_timeout_ms,
            StaticString("drain_timeout_ms must be in 1..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        if self.max_connections < 0:
            raise MerBudgetError.invalid_layout(
                StaticString("max_connections must be >= 0"),
                StaticString("MerAsgiRustSeg"),
            )
        var effective_max_connections = (
            self.max_concurrency if self.max_connections
            == 0 else self.max_connections
        )
        var conns_u32 = _check_positive_u32_range(
            effective_max_connections,
            StaticString("max_connections must be in 1..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        if self.workers < 0 or (
            self.workers > 0
            and self.workers < Int(ASGI_TOKIO_MIN_WORKER_THREADS)
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "workers must be 0 or >= ASGI_TOKIO_MIN_WORKER_THREADS (2)"
                ),
                StaticString("MerAsgiRustSeg"),
            )
        var effective_workers = (
            Int(ASGI_TOKIO_MIN_WORKER_THREADS) if self.workers
            == 0 else self.workers
        )
        var workers_u32 = _check_positive_u32_range(
            effective_workers,
            StaticString("workers must be in 2..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        if self.max_request_body_bytes < 0:
            raise MerBudgetError.invalid_layout(
                StaticString("max_request_body_bytes must be >= 0"),
                StaticString("MerAsgiRustSeg"),
            )
        if self.max_response_header_bytes < 0:
            raise MerBudgetError.invalid_layout(
                StaticString("max_response_header_bytes must be >= 0"),
                StaticString("MerAsgiRustSeg"),
            )
        if self.max_render_bytes < 0:
            raise MerBudgetError.invalid_layout(
                StaticString("max_render_bytes must be >= 0"),
                StaticString("MerAsgiPayloadSeg"),
            )
        if self.max_problem_bytes < 0:
            raise MerBudgetError.invalid_layout(
                StaticString("max_problem_bytes must be >= 0"),
                StaticString("MerAsgiPayloadSeg"),
            )
        var idle_ms_u32 = _check_u32_range(
            self.idle_timeout_ms,
            StaticString("idle_timeout_ms must be in 0..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var header_ms_u32 = _check_u32_range(
            self.header_timeout_ms,
            StaticString("header_timeout_ms must be in 0..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var max_queue_u32 = _check_u32_range(
            self.max_queue,
            StaticString("max_queue must be in 0..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var queue_wait_u32 = _check_u32_range(
            self.queue_wait_ms,
            StaticString("queue_wait_ms must be in 0..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        if self.max_queue > 0 and self.queue_wait_ms == 0:
            raise MerBudgetError.invalid_layout(
                StaticString("queue_wait_ms must be > 0 when max_queue > 0"),
                StaticString("MerAsgiRustSeg"),
            )
        if self.protocols == UInt8(0) or (
            self.protocols & ~ASGI_PROTOCOL_HTTP1_AND_HTTP2
        ) != UInt8(0):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "protocols must be a non-empty subset of HTTP/1 and HTTP/2"
                ),
                StaticString("MerAsgiRustSeg"),
            )
        if (
            self.extra_driver_slots_per_request < 0
            or self.extra_cleanup_slots_per_request < 0
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "extra_driver_slots_per_request and"
                    " extra_cleanup_slots_per_request must be >= 0"
                ),
                StaticString("MerAsgiDriverSeg"),
            )
        var diag_entries_u32 = _check_u32_range(
            self.diag_entries,
            StaticString("diag_entries must be in 0..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var diag_messages_u32 = _check_u32_range(
            self.diag_messages,
            StaticString("diag_messages must be in 0..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var diag_bytes_u32 = _check_u32_range(
            self.diag_bytes_per_message,
            StaticString("diag_bytes_per_message must be in 0..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var diag_snapshots_u32 = _check_u32_range(
            self.diag_snapshots,
            StaticString("diag_snapshots must be in 0..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var diag_disabled = (
            self.diag_entries == 0
            and self.diag_messages == 0
            and self.diag_snapshots == 0
        )
        var diag_enabled = (
            self.diag_entries > 0
            and self.diag_messages > 0
            and self.diag_bytes_per_message > 0
            and self.diag_snapshots > 0
        )
        if not (diag_disabled or diag_enabled):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "diagnostics must have all ring counts == 0 or all four"
                    " diag_* fields > 0"
                ),
                StaticString("MerAsgiRustSeg"),
            )

        # 2. Validate active feature limits and project bridge capacities.
        var ws_max_conns = 0
        var ws_max_msg_bytes = 0
        var ws_read_buf_bytes = 0
        var ws_write_buf_bytes = 0
        var ws_max_write_buf_bytes = 0
        var ws_max_frame_bytes = 0
        comptime if cfg_has_websockets[Self.Cfg]():
            ref ws_cfg = self.ws_limits()
            ws_cfg.validate()
            ws_max_conns = ws_cfg.max_connections
            ws_max_msg_bytes = ws_cfg.max_message_bytes
            ws_read_buf_bytes = ws_cfg.effective_read_buffer_bytes()
            ws_write_buf_bytes = ws_cfg.effective_write_buffer_bytes()
            ws_max_write_buf_bytes = ws_cfg.effective_max_write_buffer_bytes()
            ws_max_frame_bytes = ws_cfg.effective_frame_bytes()

        var tracing_cap_opt: Optional[TracingCapacity] = None
        comptime if (Self.Cfg.ExtensionsMask & MER_EXT_TRACING) != 0:
            ref tr_cfg = self.tracing_limits()
            tr_cfg.validate()
            tracing_cap_opt = tr_cfg.to_capacity()

        var otel_cap_opt: Optional[OtelCapacity] = None
        var otel_limits_opt: Optional[OtelExportLimits] = None
        comptime if (Self.Cfg.ExtensionsMask & MER_EXT_OTEL) != 0:
            ref ot_cfg = self.otel_limits()
            ot_cfg.validate()
            otel_cap_opt = ot_cfg.to_capacity()
            otel_limits_opt = ot_cfg.to_export_limits()

        var sql_cap_opt: Optional[SqlCapacities] = None
        comptime if (Self.Cfg.ExtensionsMask & MER_EXT_SQL) != 0:
            ref sq_cfg = self.sql_limits()
            sq_cfg.validate()
            sql_cap_opt = sq_cfg.to_capacities()

        var identity_cap_opt: Optional[IdentityCapacity] = None
        var identity_blocking_threads = 0
        comptime if (Self.Cfg.ExtensionsMask & MER_EXT_IDENTITY) != 0:
            ref id_cfg = self.identity_limits()
            id_cfg.validate()
            var id_cap = id_cfg.to_capacity()
            identity_blocking_threads = _max_int(
                Int(id_cap.max_blocking_threads), Int(id_cap.password_workers)
            )
            identity_cap_opt = id_cap

        var web_cap_opt: Optional[WebCapacities] = None
        comptime if (Self.Cfg.ExtensionsMask & MER_WEB_SEG_MASK) != 0:
            ref wb_cfg = self.web_limits()
            wb_cfg.validate()
            comptime if ext_has(Self.Cfg.ExtensionsMask, MER_EXT_PROMETHEUS):
                if not wb_cfg.prometheus_enabled:
                    raise MerBudgetError.invalid_layout(
                        StaticString(
                            "WebSecurityLimits prometheus_enabled must be True"
                            " when mer_prometheus is enabled"
                        ),
                        StaticString("MerWebSeg"),
                    )
            web_cap_opt = wb_cfg.to_capacities(self.max_concurrency)

        var cache_limits_opt: Optional[CacheLimits] = None
        var cache_live_allocs = 1
        var cache_max_entry_bytes = 0
        comptime if (Self.Cfg.ExtensionsMask & MER_CACHE_SEG_MASK) != 0:
            ref ca_cfg = self.cache_limits()
            ca_cfg.validate()
            cache_live_allocs = ca_cfg.max_entries
            cache_max_entry_bytes = ca_cfg.max_entry_bytes
            cache_limits_opt = ca_cfg.copy()

        # 3. Compute exact root header + per-segment byte slices (proving containment).
        var root_hdr: Int
        var single_hdr: Int
        try:
            root_hdr = PreparedMemory.storage_bytes(0, 0, Self.root_alignment)
            single_hdr = (
                PreparedMemory.storage_bytes(
                    1, Self.root_alignment, Self.root_alignment
                )
                - Self.root_alignment
            )
        except mem_err:
            raise MerBudgetError.from_memory(mem_err, StaticString("root"))

        if self._total_bytes <= root_hdr:
            raise MerBudgetError.total_budget_exceeded(
                self._total_bytes, root_hdr
            )
        var usable = self._total_bytes - root_hdr

        var asgi_rust_raw = _pct_slice_bytes(
            usable, Self.server_pct, Self.root_alignment
        )
        if asgi_rust_raw <= single_hdr:
            raise MerBudgetError.segment_under_demand(
                StaticString("MerAsgiRustSeg"),
                asgi_rust_raw,
                single_hdr + Self.root_alignment,
            )
        var asgi_rust_bytes = asgi_rust_raw - single_hdr

        # 4. Exact `AsgiMojoDemand.for_app` & Mojo core slot layouts.
        comptime CfgEnv = MerEnv[
            Self.Cfg.ExtensionsMask,
            Self.Cfg.IdentityCapsMask,
            Self.Cfg.IdentityPoliciesMask,
            Self.Cfg.TaskWidthValue,
            Self.Cfg.AppStateType,
        ]
        var driver_per_inv = (
            MER_STRUCTURAL_DRIVER_SLOTS_PER_INV
            + self.extra_driver_slots_per_request
        )
        var cleanup_per_inv = (
            MER_STRUCTURAL_CLEANUP_SLOTS_PER_INV
            + self.extra_cleanup_slots_per_request
        )
        var mojo_demand: AsgiMojoDemand
        try:
            mojo_demand = AsgiMojoDemand.for_app[MerError[Self.E], CfgEnv](
                self.max_concurrency,
                ws_max_conns,
                driver_per_inv,
                cleanup_per_inv,
                True,
            )
        except:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "AsgiMojoDemand.for_app rejected workload parameters"
                ),
                StaticString("MerAsgiDriverSeg"),
            )

        comptime base_driver_layout = _cfg_base_driver_layout[
            Self.Cfg, Self.E
        ]()
        comptime base_cleanup_layout = _cfg_base_cleanup_layout[
            Self.Cfg, Self.E
        ]()
        comptime ctrl_layout = _cfg_control_slot_layout[Self.Cfg]()
        if (
            base_driver_layout.alignment() > Self.root_alignment
            or mojo_demand.driver_slot_layout.alignment() > Self.root_alignment
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "root_alignment is smaller than MerAsgiDriverSeg slot"
                    " alignment"
                ),
                StaticString("MerAsgiDriverSeg"),
            )
        if base_cleanup_layout.alignment() > Self.root_alignment:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "root_alignment is smaller than MerAsgiCleanupSeg slot"
                    " alignment"
                ),
                StaticString("MerAsgiCleanupSeg"),
            )
        if ctrl_layout.alignment() > Self.root_alignment:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "root_alignment is smaller than MerControlSeg slot"
                    " alignment"
                ),
                StaticString("MerControlSeg"),
            )

        # Exact `HeaderBuf[MaxHeaders]` pending frame & recipe envelope from `AsgiMojoDemand`.
        if self.max_response_headers > MaxHeaders:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "max_response_headers exceeds compile-time MaxHeaders"
                ),
                StaticString("MerAsgiDriverSeg"),
            )
        comptime http_resp_layout = AsgiMojoDemand.http_response_slot_layout_comptime[
            MerError[Self.E], CfgEnv, MaxHeaders
        ]()
        if http_resp_layout.alignment() > Self.root_alignment:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "root_alignment is smaller than HTTP response header frame"
                    " alignment"
                ),
                StaticString("MerAsgiDriverSeg"),
            )
        var driver_slot_bytes = _align_up(
            _max_int(
                _max_int(
                    mojo_demand.driver_slot_layout.size(),
                    base_driver_layout.size(),
                ),
                http_resp_layout.size(),
            ),
            Self.root_alignment,
        )
        var cleanup_slot_bytes = _align_up(
            _max_int(base_cleanup_layout.size(), driver_slot_bytes),
            Self.root_alignment,
        )
        # Structural host slots + 1 `MerRequestState` slot per concurrent request.
        var control_slots_min = (
            cfg_structural_control_slots[Self.Cfg]() + self.max_concurrency
        )
        var control_slot_bytes = _align_up(
            ctrl_layout.size(), Self.root_alignment
        )

        var driver_slots: Int
        var cleanup_slots: Int
        var control_slots: Int
        var payload_slot_bytes: Int
        var payload_slots: Int

        if (
            self.max_concurrency
            > Int.max // MER_PAYLOAD_CONCURRENT_ALLOCS_PER_REQ
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "max_concurrency overflows payload allocation count"
                ),
                StaticString("MerAsgiPayloadSeg"),
            )
        var live_payload_allocs = (
            self.max_concurrency * MER_PAYLOAD_CONCURRENT_ALLOCS_PER_REQ
        )

        comptime if Self.app_pct > 0:
            var app_slice = _pct_slice_bytes(
                usable, Self.app_pct, Self.root_alignment
            )
            driver_slots = mojo_demand.min_driver_slots
            cleanup_slots = mojo_demand.min_cleanup_slots
            control_slots = control_slots_min
            var drv_charge: Int
            var cln_charge: Int
            var ctrl_charge: Int
            try:
                drv_charge = PreparedMemory.storage_bytes(
                    driver_slots, driver_slot_bytes, Self.root_alignment
                )
                cln_charge = PreparedMemory.storage_bytes(
                    cleanup_slots, cleanup_slot_bytes, Self.root_alignment
                )
                ctrl_charge = PreparedMemory.storage_bytes(
                    control_slots, control_slot_bytes, Self.root_alignment
                )
            except mem_err:
                raise MerBudgetError.from_memory(
                    mem_err, StaticString("MerAsgiDriverSeg")
                )
            if (
                drv_charge >= app_slice
                or cln_charge >= app_slice - drv_charge
                or ctrl_charge >= app_slice - drv_charge - cln_charge
            ):
                var required_mojo = drv_charge if drv_charge >= app_slice else (
                    drv_charge + cln_charge if cln_charge
                    >= app_slice
                    - drv_charge else drv_charge
                    + cln_charge
                    + ctrl_charge
                )
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerAsgiPayloadSeg"),
                    app_slice,
                    required_mojo,
                )
            var fixed_mojo = drv_charge + cln_charge + ctrl_charge
            var payload_slice = app_slice - fixed_mojo
            payload_slot_bytes = optimal_region_cell_bytes(
                payload_slice, live_payload_allocs, Self.root_alignment
            )
            payload_slots = max_slots_fitting_bytes(
                payload_slice, payload_slot_bytes, Self.root_alignment
            )
            if payload_slots < 1:
                var min_pay_bytes = _comptime_prepared_storage_bytes(
                    1, payload_slot_bytes, Self.root_alignment
                )
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerAsgiPayloadSeg"),
                    payload_slice,
                    min_pay_bytes,
                )
        else:
            var drv_slice = _pct_slice_bytes(
                usable, Self.driver_pct, Self.root_alignment
            )
            driver_slots = max_slots_fitting_bytes(
                drv_slice, driver_slot_bytes, Self.root_alignment
            )
            if driver_slots < mojo_demand.min_driver_slots:
                var min_drv_bytes = _comptime_prepared_storage_bytes(
                    mojo_demand.min_driver_slots,
                    driver_slot_bytes,
                    Self.root_alignment,
                )
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerAsgiDriverSeg"),
                    drv_slice,
                    min_drv_bytes,
                )

            var cln_slice = _pct_slice_bytes(
                usable, Self.cleanup_pct, Self.root_alignment
            )
            cleanup_slots = max_slots_fitting_bytes(
                cln_slice, cleanup_slot_bytes, Self.root_alignment
            )
            if cleanup_slots < mojo_demand.min_cleanup_slots:
                var min_cln_bytes = _comptime_prepared_storage_bytes(
                    mojo_demand.min_cleanup_slots,
                    cleanup_slot_bytes,
                    Self.root_alignment,
                )
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerAsgiCleanupSeg"),
                    cln_slice,
                    min_cln_bytes,
                )

            var ctrl_slice = _pct_slice_bytes(
                usable, Self.control_pct, Self.root_alignment
            )
            control_slots = max_slots_fitting_bytes(
                ctrl_slice, control_slot_bytes, Self.root_alignment
            )
            if control_slots < control_slots_min:
                var min_ctrl_bytes = _comptime_prepared_storage_bytes(
                    control_slots_min,
                    control_slot_bytes,
                    Self.root_alignment,
                )
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerControlSeg"),
                    ctrl_slice,
                    min_ctrl_bytes,
                )

            var pay_slice = _pct_slice_bytes(
                usable, Self.payload_pct, Self.root_alignment
            )
            payload_slot_bytes = optimal_region_cell_bytes(
                pay_slice, live_payload_allocs, Self.root_alignment
            )
            payload_slots = max_slots_fitting_bytes(
                pay_slice, payload_slot_bytes, Self.root_alignment
            )
            if payload_slots < 1:
                var min_pay_bytes = _comptime_prepared_storage_bytes(
                    1, payload_slot_bytes, Self.root_alignment
                )
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerAsgiPayloadSeg"),
                    pay_slice,
                    min_pay_bytes,
                )

        # Strict verification against `AsgiMojoDemand.for_app` floors.
        if (
            driver_slots < mojo_demand.min_driver_slots
            or driver_slot_bytes < mojo_demand.driver_slot_layout.size()
        ):
            raise MerBudgetError.segment_under_demand(
                StaticString("MerAsgiDriverSeg"),
                driver_slots * driver_slot_bytes,
                mojo_demand.min_driver_slots
                * mojo_demand.driver_slot_layout.size(),
            )
        if (
            cleanup_slots < mojo_demand.min_cleanup_slots
            or cleanup_slot_bytes
            < AsgiMojoDemand.cleanup_slot_layout_comptime().size()
        ):
            raise MerBudgetError.segment_under_demand(
                StaticString("MerAsgiCleanupSeg"),
                cleanup_slots * cleanup_slot_bytes,
                mojo_demand.min_cleanup_slots * cleanup_slot_bytes,
            )

        # 5. Optional extension & executable-root segment byte slices.
        var tracing_bytes = 0
        var tracing_alignment = 0
        comptime if ext_needs_tracing_seg(Self.Cfg.ExtensionsMask):
            var tr_raw = _pct_slice_bytes(
                usable, Self.tracing_pct, Self.root_alignment
            )
            if tr_raw <= single_hdr:
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerTracingSeg"),
                    tr_raw,
                    single_hdr + Self.root_alignment,
                )
            tracing_bytes = tr_raw - single_hdr
            tracing_alignment = Self.root_alignment

        var otel_bytes = 0
        var otel_alignment = 0
        comptime if ext_needs_otel_seg(Self.Cfg.ExtensionsMask):
            var ot_raw = _pct_slice_bytes(
                usable, Self.otel_pct, Self.root_alignment
            )
            if ot_raw <= single_hdr:
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerOtelSeg"),
                    ot_raw,
                    single_hdr + Self.root_alignment,
                )
            otel_bytes = ot_raw - single_hdr
            otel_alignment = Self.root_alignment

        var sql_bytes = 0
        var sql_alignment = 0
        comptime if ext_needs_sql_seg(Self.Cfg.ExtensionsMask):
            var sq_raw = _pct_slice_bytes(
                usable, Self.sql_pct, Self.root_alignment
            )
            if sq_raw <= single_hdr:
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerSqlSeg"),
                    sq_raw,
                    single_hdr + Self.root_alignment,
                )
            sql_bytes = sq_raw - single_hdr
            sql_alignment = Self.root_alignment

        var identity_bytes = 0
        var identity_alignment = 0
        comptime if ext_needs_identity_seg(Self.Cfg.ExtensionsMask):
            var id_raw = _pct_slice_bytes(
                usable, Self.identity_pct, Self.root_alignment
            )
            if id_raw <= single_hdr:
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerIdentitySeg"),
                    id_raw,
                    single_hdr + Self.root_alignment,
                )
            identity_bytes = id_raw - single_hdr
            identity_alignment = Self.root_alignment

        var web_bytes = 0
        var web_alignment = 0
        comptime if ext_needs_web_seg(Self.Cfg.ExtensionsMask):
            var wb_raw = _pct_slice_bytes(
                usable, Self.web_pct, Self.root_alignment
            )
            if wb_raw <= single_hdr:
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerWebSeg"),
                    wb_raw,
                    single_hdr + Self.root_alignment,
                )
            web_bytes = wb_raw - single_hdr
            web_alignment = Self.root_alignment

        var cache_slots = 0
        var cache_slot_bytes = 0
        var cache_alignment = 0
        comptime if ext_needs_cache_seg(Self.Cfg.ExtensionsMask):
            var cache_slice = _pct_slice_bytes(
                usable, Self.cache_pct, Self.root_alignment
            )
            cache_slot_bytes = optimal_region_cell_bytes(
                cache_slice, _max_int(1, cache_live_allocs), Self.root_alignment
            )
            cache_slots = max_slots_fitting_bytes(
                cache_slice, cache_slot_bytes, Self.root_alignment
            )
            if cache_slots < 1:
                var min_cache_bytes = _comptime_prepared_storage_bytes(
                    1, cache_slot_bytes, Self.root_alignment
                )
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerCacheSeg"),
                    cache_slice,
                    min_cache_bytes,
                )
            var cache_usable_bytes = cache_slots * cache_slot_bytes
            if cache_max_entry_bytes > cache_usable_bytes:
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerCacheSeg"),
                    cache_usable_bytes,
                    cache_max_entry_bytes,
                )
            cache_alignment = Self.root_alignment

        var process_alloc_bytes = 0
        var process_alloc_alignment = 0
        var process_alloc_ctrl_bytes = 0
        var process_alloc_ctrl_alignment = 0
        comptime if Self.process_alloc_pct > 0:
            var proc_ctrl_charge: Int
            try:
                proc_ctrl_charge = PreparedMemory.storage_bytes(
                    1, _PROCESS_ALLOC_CTRL_SLOT_BYTES, Self.root_alignment
                )
            except mem_err:
                raise MerBudgetError.from_memory(
                    mem_err, StaticString("MerProcessAllocCtrlSeg")
                )
            var proc_raw = _pct_slice_bytes(
                usable, Self.process_alloc_pct, Self.root_alignment
            )
            if proc_raw <= proc_ctrl_charge + single_hdr:
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerProcessAllocSeg"),
                    proc_raw,
                    proc_ctrl_charge + single_hdr + Self.root_alignment,
                )
            process_alloc_bytes = proc_raw - proc_ctrl_charge - single_hdr
            process_alloc_alignment = Self.root_alignment
            process_alloc_ctrl_bytes = _PROCESS_ALLOC_CTRL_SLOT_BYTES
            process_alloc_ctrl_alignment = Self.root_alignment

        # 6. Assemble and validate `MerSegmentPlan` (proves `required_root_bytes <= total_root_bytes`).
        var slots = MerSlotLayout(
            driver_slots=driver_slots,
            driver_slot_bytes=driver_slot_bytes,
            payload_slots=payload_slots,
            payload_slot_bytes=payload_slot_bytes,
            cleanup_slots=cleanup_slots,
            cleanup_slot_bytes=cleanup_slot_bytes,
            control_slots=control_slots,
            control_slot_bytes=control_slot_bytes,
            cache_slots=cache_slots,
            cache_slot_bytes=cache_slot_bytes,
        )
        var segment_plan = MerSegmentPlan(
            total_root_bytes=self._total_bytes,
            root_alignment=Self.root_alignment,
            slots=slots,
            asgi_rust_bytes=asgi_rust_bytes,
            asgi_rust_alignment=Self.root_alignment,
            driver_alignment=Self.root_alignment,
            payload_alignment=Self.root_alignment,
            cleanup_alignment=Self.root_alignment,
            control_alignment=Self.root_alignment,
            tracing_bytes=tracing_bytes,
            tracing_alignment=tracing_alignment,
            otel_bytes=otel_bytes,
            otel_alignment=otel_alignment,
            sql_bytes=sql_bytes,
            sql_alignment=sql_alignment,
            identity_bytes=identity_bytes,
            identity_alignment=identity_alignment,
            web_bytes=web_bytes,
            web_alignment=web_alignment,
            cache_alignment=cache_alignment,
            process_alloc_bytes=process_alloc_bytes,
            process_alloc_alignment=process_alloc_alignment,
            process_alloc_ctrl_bytes=process_alloc_ctrl_bytes,
            process_alloc_ctrl_alignment=process_alloc_ctrl_alignment,
        )
        segment_plan.validate[Self.Cfg.ExtensionsMask]()

        # 7. Derive exact `AsgiTokioConfig`, `AsgiHostCapacities`, and `HostPolicy`.
        var h2_enabled = (self.protocols & ASGI_PROTOCOL_HTTP2) != UInt8(0)
        var chunk_bytes = (
            RFC9113_HTTP2_MIN_FRAME_BYTES if h2_enabled else HTTP1_MIN_READ_BUFFER_BYTES
        )
        var effective_body_bytes = (
            chunk_bytes if self.max_request_body_bytes
            == 0 else self.max_request_body_bytes
        )
        var body_frames = ((effective_body_bytes - 1) // chunk_bytes) + 1
        comptime has_streaming = cfg_has_streaming_renderer[
            Self.Cfg
        ]() or ext_has(Self.Cfg.ExtensionsMask, MER_EXT_DASHBOARD)
        comptime if has_streaming:
            if body_frames < 2:
                body_frames = 2
        if h2_enabled:
            if (
                body_frames > RFC9113_HTTP2_MAX_WINDOW_BYTES // chunk_bytes
                or self.max_concurrency
                > RFC9113_HTTP2_MAX_WINDOW_BYTES // (body_frames * chunk_bytes)
            ):
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "HTTP/2 flow-control window exceeds RFC 9113 §6.9.1"
                        " maximum (2^31 - 1)"
                    ),
                    StaticString("MerAsgiRustSeg"),
                )
        var body_frames_u32 = _check_positive_u32_range(
            body_frames,
            StaticString("body_frames_per_request exceeds UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var native_byte_buffers = self.max_concurrency if has_streaming else 0
        var native_bytes_per_buffer = chunk_bytes if has_streaming else 0
        var effective_response_header_bytes = (
            RFC9113_HTTP2_HEADER_TABLE_BYTES if self.max_response_header_bytes
            == 0 else self.max_response_header_bytes
        )
        var resp_hdr_bytes_u32 = _check_positive_u32_range(
            effective_response_header_bytes,
            StaticString("max_response_header_bytes must be in 1..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )

        var max_blocking = _max_int(
            effective_workers, identity_blocking_threads
        )
        var blocking_u32 = _check_positive_u32_range(
            max_blocking,
            StaticString("max_blocking_threads exceeds UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        # Exact structural task count: connections + concurrent requests + WS + lifespan + listener
        # + optional OTel exporter task + optional Prometheus loopback host task.
        var extra_bg_tasks = (
            2
            + Int(ext_needs_otel_seg(Self.Cfg.ExtensionsMask))
            + Int(ext_has(Self.Cfg.ExtensionsMask, MER_EXT_PROMETHEUS))
        )
        var task_limit = (
            effective_max_connections
            + self.max_concurrency
            + ws_max_conns
            + extra_bg_tasks
        )
        var task_limit_u32 = _check_positive_u32_range(
            task_limit,
            StaticString("derived task_admission_limit exceeds UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        var needs_timers = (
            self.idle_timeout_ms > 0
            or self.header_timeout_ms > 0
            or self.queue_wait_ms > 0
            or ext_has(Self.Cfg.ExtensionsMask, MER_EXT_AVAILABILITY)
            or ext_has(Self.Cfg.ExtensionsMask, MER_EXT_DASHBOARD)
        )
        var prepared_timers_u32 = UInt32(
            self.max_concurrency
        ) if needs_timers else UInt32(0)

        var tokio_config = AsgiTokioConfig(
            worker_threads=workers_u32,
            max_blocking_threads=blocking_u32,
            task_admission_limit=task_limit_u32,
            blocking_admission_limit=blocking_u32,
            prepared_timers=prepared_timers_u32,
            install_os_signal_cancel=True,
            diag_entries=diag_entries_u32,
            diag_messages=diag_messages_u32,
            diag_bytes_per_message=diag_bytes_u32,
            diag_snapshots=diag_snapshots_u32,
        )
        var host_capacities = AsgiHostCapacities(
            max_connections=conns_u32,
            max_concurrent_requests=conc_u32,
            max_queued_requests=max_queue_u32,
            queue_wait_ms=queue_wait_u32,
            body_frames_per_request=body_frames_u32,
            max_body_chunk_bytes=UInt32(chunk_bytes),
            native_byte_buffers=UInt32(native_byte_buffers),
            native_bytes_per_buffer=UInt32(native_bytes_per_buffer),
            max_response_header_fields=hdr_fields_u32,
            max_response_header_bytes=resp_hdr_bytes_u32,
            max_ws_connections=UInt32(ws_max_conns),
            ws_max_message_bytes=UInt32(ws_max_msg_bytes),
            ws_read_buffer_bytes=UInt32(ws_read_buf_bytes),
            ws_write_buffer_bytes=UInt32(ws_write_buf_bytes),
            ws_max_write_buffer_bytes=UInt32(ws_max_write_buf_bytes),
            ws_max_frame_bytes=UInt32(ws_max_frame_bytes),
            max_scope_extensions=UInt32(cfg_scope_extension_count[Self.Cfg]()),
            drain_timeout_ms=drain_ms_u32,
            http1_header_timeout_ms=header_ms_u32,
            idle_timeout_ms=idle_ms_u32,
            protocols=self.protocols,
            enable_websockets=cfg_has_websockets[Self.Cfg](),
            enable_lifespan=True,
        )
        var host_policy = HostPolicy(
            drain_timeout_ms=drain_ms_u32,
            send_default_500_on_defect=True,
            send_default_503_on_refusal=True,
        )

        # 8. Query exact Rust bridge demands & derive proportional sub-partition budgets.
        # Each bridge computes its exact sub-partition floors against `demand.required_alignment`
        # (typically 64/128B); using `_max_int(CACHE_LINE_ALIGNMENT, demand.required_alignment)`
        # for the inner Rust `MemoryPlan` preserves exact alignment even when `root_alignment`
        # is larger (e.g. 4096B OS page alignment for `MerProcessAllocSeg` / AWS-LC).
        var asgi_demand: AsgiRustDemand = validate_asgi_rust_demand(
            segment_plan, tokio_config, host_capacities
        )
        var asgi_inner_align = _max_int(
            CACHE_LINE_ALIGNMENT, asgi_demand.required_alignment
        )
        var asgi_rust_budget: AsgiRustSegmentBudget
        try:
            asgi_rust_budget = asgi_demand.to_budget_for_segment(
                segment_plan.asgi_rust_bytes, asgi_inner_align
            )
        except:
            raise MerBudgetError.segment_under_demand(
                StaticString("MerAsgiRustSeg"),
                segment_plan.asgi_rust_bytes,
                asgi_demand.min_total_bytes,
            )

        var tracing_budget_opt: Optional[TracingSegmentBudget] = None
        comptime if ext_needs_tracing_seg(Self.Cfg.ExtensionsMask):
            if case .some(ref tr_cap) = tracing_cap_opt:
                var tr_demand: TracingDemand = validate_tracing_demand(
                    segment_plan, tr_cap
                )
                var tr_inner_align = _max_int(
                    CACHE_LINE_ALIGNMENT, tr_demand.required_alignment
                )
                try:
                    tracing_budget_opt = tr_demand.to_budget_for_segment(
                        segment_plan.tracing_bytes, tr_inner_align
                    )
                except:
                    raise MerBudgetError.segment_under_demand(
                        StaticString("MerTracingSeg"),
                        segment_plan.tracing_bytes,
                        tr_demand.min_total_bytes,
                    )

        var otel_budget_opt: Optional[OtelSegmentBudget] = None
        comptime if ext_needs_otel_seg(Self.Cfg.ExtensionsMask):
            if case .some(ref ot_cap) = otel_cap_opt:
                var ot_demand: OtelDemand = validate_otel_demand(
                    segment_plan, ot_cap
                )
                var ot_inner_align = _max_int(
                    CACHE_LINE_ALIGNMENT, ot_demand.required_alignment
                )
                try:
                    otel_budget_opt = ot_demand.to_budget_for_segment(
                        segment_plan.otel_bytes, ot_inner_align
                    )
                except:
                    raise MerBudgetError.segment_under_demand(
                        StaticString("MerOtelSeg"),
                        segment_plan.otel_bytes,
                        ot_demand.min_total_bytes,
                    )

        var sql_budget_opt: Optional[SqlSegmentBudget] = None
        comptime if ext_needs_sql_seg(Self.Cfg.ExtensionsMask):
            if case .some(ref sq_cap) = sql_cap_opt:
                var sq_demand: SqlDemand = validate_sql_demand(
                    segment_plan, sq_cap
                )
                var sq_inner_align = _max_int(
                    CACHE_LINE_ALIGNMENT, sq_demand.required_alignment
                )
                try:
                    sql_budget_opt = sq_demand.to_budget_for_segment(
                        segment_plan.sql_bytes, sq_inner_align
                    )
                except:
                    raise MerBudgetError.segment_under_demand(
                        StaticString("MerSqlSeg"),
                        segment_plan.sql_bytes,
                        sq_demand.min_total_bytes,
                    )

        var identity_budget_opt: Optional[IdentitySegmentBudget] = None
        comptime if ext_needs_identity_seg(Self.Cfg.ExtensionsMask):
            if case .some(ref id_cap) = identity_cap_opt:
                var id_demand: IdentityDemand = validate_identity_demand(
                    segment_plan, id_cap
                )
                var id_inner_align = _max_int(
                    CACHE_LINE_ALIGNMENT, id_demand.required_alignment
                )
                try:
                    identity_budget_opt = id_demand.to_budget_for_segment(
                        segment_plan.identity_bytes, id_inner_align
                    )
                except:
                    raise MerBudgetError.segment_under_demand(
                        StaticString("MerIdentitySeg"),
                        segment_plan.identity_bytes,
                        id_demand.min_total_segment_bytes,
                    )

        var web_budget_opt: Optional[WebSegmentBudget] = None
        comptime if ext_needs_web_seg(Self.Cfg.ExtensionsMask):
            if case .some(ref wb_cap) = web_cap_opt:
                var wb_demand: WebDemand = validate_web_demand(
                    segment_plan, wb_cap
                )
                var wb_inner_align = _max_int(
                    CACHE_LINE_ALIGNMENT, wb_demand.required_alignment
                )
                try:
                    web_budget_opt = wb_demand.to_budget_for_segment(
                        segment_plan.web_bytes, wb_inner_align
                    )
                except:
                    raise MerBudgetError.segment_under_demand(
                        StaticString("MerWebSeg"),
                        segment_plan.web_bytes,
                        wb_demand.min_total_segment_bytes,
                    )

        # 9. Derive exact response render & RFC 9457 problem bounds against `MerAsgiPayloadSeg`.
        var total_payload_usable = payload_slots * payload_slot_bytes
        var effective_render_bytes: Int
        if self.max_render_bytes == 0:
            effective_render_bytes = (
                total_payload_usable // self.max_concurrency
            )
            if effective_render_bytes <= 0:
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerAsgiPayloadSeg"),
                    total_payload_usable,
                    self.max_concurrency,
                )
        else:
            if self.max_render_bytes > total_payload_usable:
                raise MerBudgetError.segment_under_demand(
                    StaticString("MerAsgiPayloadSeg"),
                    total_payload_usable,
                    self.max_render_bytes,
                )
            effective_render_bytes = self.max_render_bytes

        var effective_problem_bytes = (
            effective_response_header_bytes if self.max_problem_bytes
            == 0 else self.max_problem_bytes
        )
        if effective_problem_bytes > total_payload_usable:
            raise MerBudgetError.segment_under_demand(
                StaticString("MerAsgiPayloadSeg"),
                total_payload_usable,
                effective_problem_bytes,
            )

        return MerResolvedPlan(
            total_root_bytes=self._total_bytes,
            root_alignment=Self.root_alignment,
            segment_plan=segment_plan,
            tokio_config=tokio_config,
            host_capacities=host_capacities,
            host_policy=host_policy,
            asgi_rust_budget=asgi_rust_budget,
            max_response_headers=self.max_response_headers,
            max_problem_bytes=effective_problem_bytes,
            max_render_bytes=effective_render_bytes,
            tracing_cap=tracing_cap_opt^,
            tracing_budget=tracing_budget_opt^,
            otel_cap=otel_cap_opt^,
            otel_limits=otel_limits_opt^,
            otel_budget=otel_budget_opt^,
            sql_cap=sql_cap_opt^,
            sql_budget=sql_budget_opt^,
            identity_cap=identity_cap_opt^,
            identity_budget=identity_budget_opt^,
            web_cap=web_cap_opt^,
            web_budget=web_budget_opt^,
            cache_limits=cache_limits_opt^,
        )


# ---------------------------------------------------------------------------
# 6. Ergonomic Value-Parameter Convenience Factory (`server_limits[APP_CFG, ...]`)
# ---------------------------------------------------------------------------


def server_limits[
    CfgType: MerConfigSpec,
    //,
    cfg: CfgType,
    memory: Int = 0,
    server_pct: Int = 0,
    app_pct: Int = 0,
    driver_pct: Int = 0,
    payload_pct: Int = 0,
    cleanup_pct: Int = 0,
    control_pct: Int = 0,
    tracing_pct: Int = 0,
    otel_pct: Int = 0,
    sql_pct: Int = 0,
    identity_pct: Int = 0,
    web_pct: Int = 0,
    cache_pct: Int = 0,
    process_alloc_pct: Int = 0,
    E: Movable & Deinitable = NoneType,
    root_alignment: Int = CACHE_LINE_ALIGNMENT,
    MemArg: Movable & Deinitable = NoneType,
    SqlArg: Movable & Deinitable = NoneType,
    IdentityArg: Movable & Deinitable = NoneType,
    OtelArg: Movable & Deinitable = NoneType,
    TracingArg: Movable & Deinitable = NoneType,
    WebArg: Movable & Deinitable = NoneType,
    CacheArg: Movable & Deinitable = NoneType,
    WsArg: Movable & Deinitable = NoneType,
](
    *,
    max_concurrency: Int,
    max_response_headers: Int,
    drain_timeout_ms: Int,
    var memory_bytes: MemArg = rebind_var[MemArg](NoneType()),
    max_connections: Int = 0,
    workers: Int = 0,
    max_request_body_bytes: Int = 0,
    max_response_header_bytes: Int = 0,
    max_render_bytes: Int = 0,
    max_problem_bytes: Int = 0,
    idle_timeout_ms: Int = 0,
    header_timeout_ms: Int = 0,
    max_queue: Int = 0,
    queue_wait_ms: Int = 0,
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    extra_driver_slots_per_request: Int = 0,
    extra_cleanup_slots_per_request: Int = 0,
    diag_entries: Int = 0,
    diag_messages: Int = 0,
    diag_bytes_per_message: Int = 0,
    diag_snapshots: Int = 0,
    var sql: SqlArg = rebind_var[SqlArg](NoneType()),
    var identity: IdentityArg = rebind_var[IdentityArg](NoneType()),
    var otel: OtelArg = rebind_var[OtelArg](NoneType()),
    var tracing: TracingArg = rebind_var[TracingArg](NoneType()),
    var web: WebArg = rebind_var[WebArg](NoneType()),
    var cache: CacheArg = rebind_var[CacheArg](NoneType()),
    var ws: WsArg = rebind_var[WsArg](NoneType()),
) -> ServerLimits[
    CfgType,
    memory,
    server_pct,
    app_pct,
    driver_pct,
    payload_pct,
    cleanup_pct,
    control_pct,
    tracing_pct,
    otel_pct,
    sql_pct,
    identity_pct,
    web_pct,
    cache_pct,
    process_alloc_pct,
    E,
    root_alignment,
]:
    """Construct `ServerLimits[CfgType, ...]` directly from a `comptime` config value `APP_CFG` without `type_of(...)`.
    """
    return ServerLimits[
        CfgType,
        memory,
        server_pct,
        app_pct,
        driver_pct,
        payload_pct,
        cleanup_pct,
        control_pct,
        tracing_pct,
        otel_pct,
        sql_pct,
        identity_pct,
        web_pct,
        cache_pct,
        process_alloc_pct,
        E,
        root_alignment,
    ](
        max_concurrency=max_concurrency,
        max_response_headers=max_response_headers,
        drain_timeout_ms=drain_timeout_ms,
        memory_bytes=memory_bytes^,
        max_connections=max_connections,
        workers=workers,
        max_request_body_bytes=max_request_body_bytes,
        max_response_header_bytes=max_response_header_bytes,
        max_render_bytes=max_render_bytes,
        max_problem_bytes=max_problem_bytes,
        idle_timeout_ms=idle_timeout_ms,
        header_timeout_ms=header_timeout_ms,
        max_queue=max_queue,
        queue_wait_ms=queue_wait_ms,
        protocols=protocols,
        extra_driver_slots_per_request=extra_driver_slots_per_request,
        extra_cleanup_slots_per_request=extra_cleanup_slots_per_request,
        diag_entries=diag_entries,
        diag_messages=diag_messages,
        diag_bytes_per_message=diag_bytes_per_message,
        diag_snapshots=diag_snapshots,
        sql=sql^,
        identity=identity^,
        otel=otel^,
        tracing=tracing^,
        web=web^,
        cache=cache^,
        ws=ws^,
    )


def comptime_assert_exact_asgi_demand[
    tokio_cfg: AsgiTokioConfig,
    host_caps: AsgiHostCapacities,
    segment_bytes: Int,
    root_alignment: Int = CACHE_LINE_ALIGNMENT,
]():
    """Verify at `mojo build` `comptime` that `segment_bytes` & `root_alignment` satisfy exact
    Rust ASGI demand for `(tokio_cfg, host_caps)` (Negative Proof #75).
    """
    comptime demand = comptime_query_asgi_demand[tokio_cfg, host_caps]()
    comptime assert (
        root_alignment >= demand.required_align
    ), "ServerLimits: root_alignment is below exact Rust ASGI required alignment"
    comptime assert (
        segment_bytes >= demand.min_total_bytes
    ), "ServerLimits: server_pct slice is below exact Rust ASGI demand for consumer capacities"


def comptime_assert_exact_sql_demand[
    cap: SqlCapacities,
    segment_bytes: Int,
    root_alignment: Int = CACHE_LINE_ALIGNMENT,
]():
    """Verify at `mojo build` `comptime` that `segment_bytes` satisfies exact Rust SQL demand."""
    comptime demand = comptime_query_sql_demand[cap]()
    comptime assert (
        root_alignment >= demand.required_align
    ), "ServerLimits: root_alignment is below exact Rust SQL required alignment"
    comptime assert (
        segment_bytes >= demand.min_total_bytes
    ), "ServerLimits: sql_pct slice is below exact Rust SQL demand for consumer capacities"


def comptime_assert_exact_identity_demand[
    cap: IdentityCapacity,
    segment_bytes: Int,
    root_alignment: Int = CACHE_LINE_ALIGNMENT,
]():
    """Verify at `mojo build` `comptime` that `segment_bytes` satisfies exact Rust Identity demand."""
    comptime demand = comptime_query_identity_demand[cap]()
    comptime assert (
        root_alignment >= demand.required_align
    ), "ServerLimits: root_alignment is below exact Rust Identity required alignment"
    comptime assert (
        segment_bytes >= demand.min_total_bytes
    ), "ServerLimits: identity_pct slice is below exact Rust Identity demand for consumer capacities"


def comptime_assert_exact_tracing_demand[
    cap: TracingCapacity,
    segment_bytes: Int,
    root_alignment: Int = CACHE_LINE_ALIGNMENT,
]():
    """Verify at `mojo build` `comptime` that `segment_bytes` satisfies exact Rust Tracing demand."""
    comptime demand = comptime_query_tracing_demand[cap]()
    comptime assert (
        root_alignment >= demand.required_alignment
    ), "ServerLimits: root_alignment is below exact Rust Tracing required alignment"
    comptime assert (
        segment_bytes >= demand.min_total_bytes
    ), "ServerLimits: tracing_pct slice is below exact Rust Tracing demand for consumer capacities"


def comptime_assert_exact_otel_demand[
    cap: OtelCapacity,
    segment_bytes: Int,
    root_alignment: Int = CACHE_LINE_ALIGNMENT,
]():
    """Verify at `mojo build` `comptime` that `segment_bytes` satisfies exact Rust OTel demand."""
    comptime demand = comptime_query_otel_demand[cap]()
    comptime assert (
        root_alignment >= demand.required_alignment
    ), "ServerLimits: root_alignment is below exact Rust OTel required alignment"
    comptime assert (
        segment_bytes >= demand.min_total_bytes
    ), "ServerLimits: otel_pct slice is below exact Rust OTel demand for consumer capacities"


def comptime_assert_exact_web_demand[
    cap: WebCapacities,
    segment_bytes: Int,
    root_alignment: Int = CACHE_LINE_ALIGNMENT,
]():
    """Verify at `mojo build` `comptime` that `segment_bytes` satisfies exact Rust Web demand."""
    comptime demand = comptime_query_web_demand[cap]()
    comptime assert (
        root_alignment >= demand.required_alignment
    ), "ServerLimits: root_alignment is below exact Rust Web required alignment"
    comptime assert (
        segment_bytes >= demand.min_total_bytes
    ), "ServerLimits: web_pct slice is below exact Rust Web demand for consumer capacities"
