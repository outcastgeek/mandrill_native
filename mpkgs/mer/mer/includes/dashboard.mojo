"""Opt-in `mer.includes.dashboard` module over `mpkgs/effect_server_web` dashboard & diagnostics.

Provides:
- `mer_dashboard()` / `MerDashboardInclude`: compile-time `MerConfig` include enabling
  `MER_EXT_DASHBOARD` (unlocking `MerCacheSeg` and `ProtectedDashboard` in `MerEnv`).
- `mer_dashboard_routes[page_path, live_path]()` / `MerDashboardRoutesInclude`: compile-time
  `MerConfig` include enabling `MER_EXT_DASHBOARD` and declaring consumer-supplied HTML page
  and Datastar SSE live-stream routes (zero hardcoded default paths).
- `MerDashboardRuntime`, `prepare_mer_dashboard`, `stream_mer_dashboard_live_sse`, and
  `stream_mer_dashboard_telemetry_sse` over `ProtectedDashboard`, `OperationTracker`,
  `RuntimeSampler`, and `stream_dashboard_live_sse`.
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_METHOD_GET,
    ASGI_METHOD_HEAD,
    AsgiError,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HttpPhase,
    HttpResponseHandle,
)
from effect_server_web import (
    AvailabilityReport,
    DashboardPolicy,
    DiagnosticsSnapshot,
    OperationGuard,
    OperationTracker,
    ProtectedDashboard,
    RuntimeSampler,
    WebError,
    WebHtmlContext,
    WebRuntimeHandle,
    stream_dashboard_live_sse,
    stream_dashboard_telemetry_sse,
)
from ..config import (
    ACT_FLAG_NONE,
    ActionAppend,
    ActionEmpty,
    MER_EXT_DASHBOARD,
    NoTarget,
    RouteAction,
)
from ..configurator import Configurator
from ..http import MerResponse


# ---------------------------------------------------------------------------
# 1. Compile-Time `Configurator` Includes
# ---------------------------------------------------------------------------

comptime MER_DASHBOARD_PAGE_METHOD_MASK: UInt32 = (
    ASGI_METHOD_GET | ASGI_METHOD_HEAD
)

comptime MerDashboardInclude = Configurator[ActionEmpty, MER_EXT_DASHBOARD]

comptime MerDashboardRoutesActions[
    page_path: StaticString, live_path: StaticString
] = ActionAppend[
    ActionAppend[
        ActionEmpty,
        RouteAction[
            StaticString("mer_dashboard_page"),
            page_path,
            MER_DASHBOARD_PAGE_METHOD_MASK,
            NoTarget,
            StaticString(""),
            ACT_FLAG_NONE,
            NoTarget,
        ],
    ],
    RouteAction[
        StaticString("mer_dashboard_live"),
        live_path,
        ASGI_METHOD_GET,
        NoTarget,
        StaticString(""),
        ACT_FLAG_NONE,
        NoTarget,
    ],
]

comptime MerDashboardRoutesInclude[
    page_path: StaticString, live_path: StaticString
] = Configurator[
    MerDashboardRoutesActions[page_path, live_path], MER_EXT_DASHBOARD
]


def mer_dashboard() -> MerDashboardInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_DASHBOARD`."""
    return MerDashboardInclude()


def mer_dashboard_routes[
    page_path: StaticString, live_path: StaticString
]() -> MerDashboardRoutesInclude[page_path, live_path]:
    """Return the opt-in `Configurator` include enabling `MER_EXT_DASHBOARD` and declaring
    consumer-supplied `page_path` (`GET | HEAD`) and `live_path` (`GET`) routes.
    """
    return (
        Configurator[ActionEmpty, MER_EXT_DASHBOARD]()
        .add_route[
            StaticString("mer_dashboard_page"),
            page_path,
            MER_DASHBOARD_PAGE_METHOD_MASK,
        ]()
        .add_route[
            StaticString("mer_dashboard_live"),
            live_path,
            ASGI_METHOD_GET,
        ]()
    )


# ---------------------------------------------------------------------------
# 2. Runtime Bundle & Prepare / Render / Live SSE Helpers
# ---------------------------------------------------------------------------


struct MerDashboardRuntime(Movable, UnsafeAuditedCapture):
    """Prepared operator dashboard bundle owning `OperationTracker`, `RuntimeSampler`,
    and `ProtectedDashboard` strictly inside consumer `control_mem`.
    """

    var tracker: OperationTracker
    var sampler: RuntimeSampler
    var dashboard: ProtectedDashboard

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var tracker: OperationTracker,
        var sampler: RuntimeSampler,
        var dashboard: ProtectedDashboard,
    ):
        self.tracker = tracker^
        self.sampler = sampler^
        self.dashboard = dashboard^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.tracker.try_clone(),
            self.sampler.try_clone(),
            self.dashboard.try_clone(),
        )

    def begin_operation(self) raises WebError -> OperationGuard:
        """Start tracking an in-flight operation via `OperationTracker.begin()`.
        """
        return self.tracker.begin()

    def sample_now(self) raises WebError -> DiagnosticsSnapshot:
        """Refresh and broadcast a live `DiagnosticsSnapshot` to all parked SSE subscribers.
        """
        return self.sampler.sample_now()

    def latest_snapshot(self) raises WebError -> DiagnosticsSnapshot:
        """Read the latest published `DiagnosticsSnapshot` without cloning `WatchReceiver`.
        """
        return self.sampler.latest()

    def render_page_response(
        self,
        operator_authorized: Bool,
        ctx: WebHtmlContext,
        title_text: StringSpan,
        availability: AvailabilityReport,
        payload_alloc: RegionAllocator,
    ) raises WebError -> MerResponse:
        """Render the operator-authorized HTML5 dashboard page into a zero-copy `MerResponse`.
        """
        var snapshot = self.sampler.latest()
        var body = self.dashboard.render_page_bytes(
            operator_authorized,
            ctx,
            title_text,
            snapshot,
            availability,
            payload_alloc,
        )
        return MerResponse.html(body^).with_cache_control(String("no-store"))

    def stream_live_sse[
        E: Movable & Deinitable,
        R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
        native_error: def(AsgiError) thin -> E,
        on_memory: def(MemoryError) thin -> E,
    ](
        self,
        operator_authorized: Bool,
        availability: AvailabilityReport,
        var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
        construction: EffectConstruction[E, R],
        max_events: Int,
        event_prefix: StringSpan,
    ) raises WebError -> Effect[
        HttpResponseHandle[HttpPhase.complete, False, True], E, R
    ]:
        """Stream live Datastar SSE updates subscribed to `RuntimeSampler.subscribe()`.
        """
        return stream_dashboard_live_sse[E, R, native_error, on_memory](
            self.dashboard,
            operator_authorized,
            self.sampler,
            availability,
            handle^,
            construction,
            max_events,
            event_prefix,
        )

    def into_parts(
        deinit self,
    ) -> Tuple[OperationTracker, RuntimeSampler, ProtectedDashboard]:
        return (self.tracker^, self.sampler^, self.dashboard^)


def prepare_mer_dashboard(
    web_rt: WebRuntimeHandle,
    control_mem: PreparedMemory,
    var policy: DashboardPolicy,
    sample_interval_ms: Int,
) raises WebError -> MerDashboardRuntime:
    """Prepare `OperationTracker`, `RuntimeSampler`, and `ProtectedDashboard` in `control_mem`.
    """
    var tracker = OperationTracker.create(control_mem)
    var sampler = RuntimeSampler.create(
        web_rt, control_mem, tracker, sample_interval_ms
    )
    var dashboard = ProtectedDashboard.create(control_mem, policy^)
    return MerDashboardRuntime(tracker^, sampler^, dashboard^)


def stream_mer_dashboard_live_sse[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    runtime: MerDashboardRuntime,
    operator_authorized: Bool,
    availability: AvailabilityReport,
    var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
    construction: EffectConstruction[E, R],
    max_events: Int,
    event_prefix: StringSpan,
) raises WebError -> Effect[
    HttpResponseHandle[HttpPhase.complete, False, True], E, R
]:
    """Stream continuous Datastar SSE updates over linear `HttpResponseHandle` via `stream_dashboard_live_sse`.
    """
    return runtime.stream_live_sse[E, R, native_error, on_memory](
        operator_authorized,
        availability,
        handle^,
        construction,
        max_events,
        event_prefix,
    )


def stream_mer_dashboard_telemetry_sse[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    dashboard: ProtectedDashboard,
    operator_authorized: Bool,
    var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
    construction: EffectConstruction[E, R],
    snapshot: DiagnosticsSnapshot,
    availability: AvailabilityReport,
    payload_allocator: RegionAllocator,
    event_id: StringSpan,
) raises WebError -> Effect[
    HttpResponseHandle[HttpPhase.complete, False, True], E, R
]:
    """Stream a single operator-authorized Datastar SSE snapshot via `stream_dashboard_telemetry_sse`.
    """
    return stream_dashboard_telemetry_sse[E, R, native_error, on_memory](
        dashboard,
        operator_authorized,
        handle^,
        construction,
        snapshot,
        availability,
        payload_allocator,
        event_id,
    )
