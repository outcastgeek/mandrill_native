"""Operator-authorized HTML + Datastar SSE telemetry dashboard built directly on `mpkgs/effect_html`.

Mirrors `crates/effect_server_web/src/dashboard.rs`:
- Explicit `DashboardPolicy` with caller-supplied paths, finite HTML/SSE byte limits, and session quota.
- Operator authorization is checked explicitly on every page load AND every SSE stream connection.
- Renders HTML5 dashboard pages and live `datastar-patch-elements` / `datastar-patch-signals` SSE frames
  directly via `effect_html`'s `HtmlBuilder` and `effect_html.asgi` linear `HttpResponseHandle` combinators!
- `stream_dashboard_live_sse` subscribes to `RuntimeSampler.subscribe()` (`effect.WatchReceiver`)
  and iterates via `effect.core.iteration.iterate_with_storage` at 0% idle CPU and O(1) memory until
  `max_events` is reached, the sampler closes, the client disconnects, or the request is cancelled.
"""

from std.collections.string import StringSpan
from std.ffi import c_size_t
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailureReason,
    MemoryError,
    Outcome,
    PendingOperation,
    PreparedMemory,
    Refusal,
    RegionAllocator,
    RunContext,
)
from effect.concurrent.watch import WatchError, WatchReceiver
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.iteration import iterate_with_storage
from effect.encoding.owned import EncodingBytes
from effect.schema.owned_writer import JsonWriter
from effect.schema.writer_state import JsonWriterPolicy
from asgi import (
    AsgiBytes,
    AsgiError,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HttpPhase,
    HttpResponseHandle,
)
from effect_html import (
    HTML_CAP_DATASTAR,
    HtmlBuilder,
    HtmlNode,
    HtmlSink,
    inert_html,
)
from effect_html.asgi import (
    datastar_patch_elements,
    datastar_patch_signals,
    finish_datastar_sse,
    start_datastar_sse,
)
from .admission import SessionAdmission, SessionPermit
from .availability import AvailabilityReport, probe_role_name, signal_state_name
from .diagnostics import DiagnosticsSnapshot, RuntimeSampler
from .errors import WEB_ERR_MEMORY, WebError
from .rendering import WebHtmlContext, map_html_error, render_web_page_bytes

comptime DASHBOARD_FRAGMENT_TARGET: StaticString = "runtime-snapshot"
# Exact JSON depth for flat signals object `{version, pid, rss_bytes, active_ops, accepting_traffic}`.
comptime _DASHBOARD_SIGNALS_JSON_DEPTH = 2


struct DashboardPolicy(Copyable, Movable, UnsafeAuditedCapture):
    """Explicit paths, finite output bounds, session quota, and drain listener count (zero defaults).
    """

    var page_path: String
    var live_path: String
    var max_html_bytes: Int
    var max_sse_frame_bytes: Int
    var max_sessions: Int
    var session_drain_listeners: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var page_path: String,
        var live_path: String,
        max_html_bytes: Int,
        max_sse_frame_bytes: Int,
        max_sessions: Int,
        session_drain_listeners: Int,
    ) raises WebError:
        if (
            len(page_path.as_bytes()) == 0
            or len(live_path.as_bytes()) == 0
            or max_html_bytes <= 0
            or max_sse_frame_bytes <= 0
            or max_sessions <= 0
            or session_drain_listeners < 0
        ):
            raise WebError.configuration(
                String(
                    "DashboardPolicy requires non-empty paths, positive"
                    " bounds/sessions, and non-negative session_drain_listeners"
                )
            )
        self.page_path = page_path^
        self.live_path = live_path^
        self.max_html_bytes = max_html_bytes
        self.max_sse_frame_bytes = max_sse_frame_bytes
        self.max_sessions = max_sessions
        self.session_drain_listeners = session_drain_listeners

    def __init__(out self, *, copy: Self):
        self.page_path = copy.page_path.copy()
        self.live_path = copy.live_path.copy()
        self.max_html_bytes = copy.max_html_bytes
        self.max_sse_frame_bytes = copy.max_sse_frame_bytes
        self.max_sessions = copy.max_sessions
        self.session_drain_listeners = copy.session_drain_listeners


struct _DashboardPanelNode(HtmlNode, UnsafeAuditedCapture):
    """Shared `#runtime-snapshot` HTML5 telemetry panel used by both full page and Datastar SSE patches.
    """

    var service: String
    var role: String
    var status: String
    var version: String
    var pid: String
    var cpu: String
    var rss: String
    var active: String
    var completed: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        snapshot: DiagnosticsSnapshot,
        availability: AvailabilityReport,
    ):
        self.service = availability.service.copy()
        self.role = String(probe_role_name(availability.role))
        if not availability.accepting_traffic:
            self.status = String("unavailable")
        elif availability.degraded or snapshot.degraded:
            self.status = String("degraded")
        else:
            self.status = String("ok")
        self.version = String(snapshot.version)
        self.pid = String(snapshot.process.process_id)
        self.cpu = String(snapshot.process.total_cpu_micros())
        self.rss = String(snapshot.process.peak_resident_bytes)
        self.active = String(snapshot.operations.active_operations)
        self.completed = String(snapshot.operations.total_completed)

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var h = inert_html()
        h.section(
            (
                h.id(DASHBOARD_FRAGMENT_TARGET),
                h.attr["data-version"](StringSpan(self.version)),
            ),
            (
                h.h2((), (h.text(StringSpan(self.service)),)),
                h.p(
                    (h.cls("status"),),
                    (
                        h.text("Role: "),
                        h.span((), (h.text(StringSpan(self.role)),)),
                        h.text(" | Status: "),
                        h.span((), (h.text(StringSpan(self.status)),)),
                    ),
                ),
                h.ul(
                    (h.cls("metrics"),),
                    (
                        h.li(
                            (),
                            (
                                h.text("PID: "),
                                h.span((), (h.text(StringSpan(self.pid)),)),
                            ),
                        ),
                        h.li(
                            (),
                            (
                                h.text("CPU (us): "),
                                h.span((), (h.text(StringSpan(self.cpu)),)),
                            ),
                        ),
                        h.li(
                            (),
                            (
                                h.text("Peak RSS (bytes): "),
                                h.span((), (h.text(StringSpan(self.rss)),)),
                            ),
                        ),
                        h.li(
                            (),
                            (
                                h.text("Active Ops: "),
                                h.span((), (h.text(StringSpan(self.active)),)),
                            ),
                        ),
                        h.li(
                            (),
                            (
                                h.text("Completed Ops: "),
                                h.span(
                                    (), (h.text(StringSpan(self.completed)),)
                                ),
                            ),
                        ),
                    ),
                ),
            ),
        ).emit_node(sink)


struct ProtectedDashboard(Movable, UnsafeAuditedCapture):
    """Operator-authorized HTML + Datastar SSE telemetry dashboard built on `mpkgs/effect_html`.
    """

    var policy: DashboardPolicy
    var sessions: SessionAdmission

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, var policy: DashboardPolicy, var sessions: SessionAdmission
    ):
        self.policy = policy^
        self.sessions = sessions^

    @staticmethod
    def create(
        control_memory: PreparedMemory, var policy: DashboardPolicy
    ) raises WebError -> Self:
        var sessions = SessionAdmission.create(
            control_memory, policy.max_sessions, policy.session_drain_listeners
        )
        return Self(policy^, sessions^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.policy.copy(), self.sessions.try_clone())

    def acquire_live_session(
        self, operator_authorized: Bool
    ) raises WebError -> SessionPermit:
        """Enforce operator authorization AND bounded live-session admission."""
        if not operator_authorized:
            raise WebError.rejected(
                String("dashboard operator authorization denied")
            )
        return self.sessions.try_acquire()

    def render_page_bytes(
        self,
        operator_authorized: Bool,
        ctx: WebHtmlContext,
        title_text: StringSpan,
        snapshot: DiagnosticsSnapshot,
        availability: AvailabilityReport,
        payload_allocator: RegionAllocator,
    ) raises WebError -> AsgiBytes:
        """Render the initial operator HTML5 dashboard page with CSP nonce + Datastar live trigger.
        """
        if not operator_authorized:
            raise WebError.rejected(
                String("dashboard operator authorization denied")
            )

        var h = ctx.builder()
        var datastar_init = String("@get('") + self.policy.live_path + "')"
        var panel = _DashboardPanelNode(snapshot, availability)
        var doc = h.document(
            (h.locale_attr(),),
            (
                h.head(
                    (),
                    (
                        h.meta((h.attr["charset"]("utf-8"),)),
                        h.title((), (h.text(title_text),)),
                        h.script_inline(
                            (),
                            StringSpan("window.__dashboardReady = true;"),
                        ),
                    ),
                ),
                h.body(
                    (h.data_init(StringSpan(datastar_init)),),
                    (
                        h.main_el(
                            (h.cls("operator-dashboard"),),
                            (
                                h.h1((), (h.text(title_text),)),
                                panel^,
                            ),
                        ),
                    ),
                ),
            ),
        )
        return render_web_page_bytes(
            doc, payload_allocator, self.policy.max_html_bytes
        )

    def render_sse_patch_elements(
        self,
        operator_authorized: Bool,
        snapshot: DiagnosticsSnapshot,
        availability: AvailabilityReport,
        payload_allocator: RegionAllocator,
        event_id: StringSpan = StringSpan(""),
    ) raises WebError -> AsgiBytes:
        """Render a zero-copy `datastar-patch-elements` SSE frame targeting `#runtime-snapshot`.
        """
        if not operator_authorized:
            raise WebError.rejected(
                String("dashboard operator authorization denied")
            )
        var panel = _DashboardPanelNode(snapshot, availability)
        var selector = String("#") + String(DASHBOARD_FRAGMENT_TARGET)
        try:
            return datastar_patch_elements(
                panel,
                StringSpan(selector),
                payload_allocator,
                self.policy.max_sse_frame_bytes,
                StringSpan("outer"),
                event_id,
            )
        except html_err:
            raise map_html_error(html_err^)

    def render_sse_patch_signals(
        self,
        operator_authorized: Bool,
        snapshot: DiagnosticsSnapshot,
        availability: AvailabilityReport,
        payload_allocator: RegionAllocator,
        event_id: StringSpan = StringSpan(""),
    ) raises WebError -> AsgiBytes:
        """Render a zero-copy `datastar-patch-signals` SSE frame with safe numeric telemetry.
        """
        if not operator_authorized:
            raise WebError.rejected(
                String("dashboard operator authorization denied")
            )
        var output: EncodingBytes
        try:
            var writer = JsonWriter.new(
                JsonWriterPolicy(
                    self.policy.max_sse_frame_bytes,
                    _DASHBOARD_SIGNALS_JSON_DEPTH,
                ),
                payload_allocator.memory(),
            )
            writer.begin_object()
            writer.property(StringSpan("version"))
            writer.u64(snapshot.version)
            writer.property(StringSpan("pid"))
            writer.u64(UInt64(snapshot.process.process_id))
            writer.property(StringSpan("rss_bytes"))
            writer.u64(snapshot.process.peak_resident_bytes)
            writer.property(StringSpan("active_ops"))
            writer.u64(UInt64(snapshot.operations.active_operations))
            writer.property(StringSpan("accepting_traffic"))
            writer.boolean(availability.accepting_traffic)
            writer.end_object()
            output = writer^.finish()
        except issue:
            if case .some(mem_err) = issue.memory:
                raise WebError.memory(mem_err)
            raise WebError.metadata(
                String("dashboard signals JSON encode failed")
            )
        try:
            return datastar_patch_signals(
                StringSpan(unsafe_from_utf8=output.as_slice()),
                payload_allocator,
                self.policy.max_sse_frame_bytes,
                False,
                event_id,
            )
        except html_err:
            raise map_html_error(html_err^)


# ---------------------------------------------------------------------------
# Single-Snapshot Datastar SSE (One-Shot Owned Captures, Zero Raw Pointers)
# ---------------------------------------------------------------------------


struct _DashSseFrameCap(Movable, UnsafeAuditedCapture):
    var elements_frame: AsgiBytes
    var signals_frame: AsgiBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, var elements_frame: AsgiBytes, var signals_frame: AsgiBytes
    ):
        self.elements_frame = elements_frame^
        self.signals_frame = signals_frame^

    def into_parts(deinit self) -> Tuple[AsgiBytes, AsgiBytes]:
        return (self.elements_frame^, self.signals_frame^)


struct _DashSseFinishCap(Movable, UnsafeAuditedCapture):
    var signals_frame: AsgiBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var signals_frame: AsgiBytes):
        self.signals_frame = signals_frame^

    def into_frame(deinit self) -> AsgiBytes:
        return self.signals_frame^


def _detach_http_inv[
    phase: Int
](var handle: HttpResponseHandle[phase, False, True]) -> c_size_t where (
    phase == HttpPhase.started or phase == HttpPhase.body_streaming
):
    var inv = handle._invocation
    handle^.abort()
    return inv


def _dash_sse_finish[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _DashSseFinishCap,
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        handle^.abort()
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    return finish_datastar_sse[E, R](
        handle^, c, native_error, cap^.into_frame()
    )


def _dash_sse_after_start[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _DashSseFrameCap,
    var handle: HttpResponseHandle[HttpPhase.started, False, True],
    mut env: R,
) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        handle^.abort()
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    var elem, sig = cap^.into_parts()
    return handle^.send_chunk[
        _DashSseFinishCap,
        HttpResponseHandle[HttpPhase.complete, False, True],
        E,
        R,
        _dash_sse_finish[E, R, native_error, on_memory],
    ](c, native_error, elem^, _DashSseFinishCap(sig^))


def stream_dashboard_telemetry_sse[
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
    """Stream one operator-authorized Datastar SSE snapshot (`datastar-patch-elements` + `datastar-patch-signals`) over linear `HttpResponseHandle`.

    For continuous live subscriptions backed by `RuntimeSampler.subscribe()` (`effect.WatchReceiver`),
    use `stream_dashboard_live_sse`.
    """
    var elements_frame: AsgiBytes
    var signals_frame: AsgiBytes
    try:
        elements_frame = dashboard.render_sse_patch_elements(
            operator_authorized,
            snapshot,
            availability,
            payload_allocator,
            event_id,
        )
        signals_frame = dashboard.render_sse_patch_signals(
            operator_authorized,
            snapshot,
            availability,
            payload_allocator,
            event_id,
        )
    except web_err:
        handle^.abort()
        raise web_err^
    return start_datastar_sse[
        _DashSseFrameCap,
        HttpResponseHandle[HttpPhase.complete, False, True],
        E,
        R,
        _dash_sse_after_start[E, R, native_error, on_memory],
    ](
        handle^,
        construction,
        native_error,
        _DashSseFrameCap(elements_frame^, signals_frame^),
    )


# ---------------------------------------------------------------------------
# Live Continuous Datastar SSE Backed by `RuntimeSampler.subscribe()` (`WatchReceiver`)
# ---------------------------------------------------------------------------


struct _LiveDashSseMeta(Movable, UnsafeAuditedCapture):
    """Live SSE state carried across chunks without holding the linear `HttpResponseHandle`.
    """

    var dashboard: ProtectedDashboard
    var permit: SessionPermit
    var rx: WatchReceiver[DiagnosticsSnapshot]
    var availability: AvailabilityReport
    var event_prefix: String
    var max_events: Int
    var emitted: Int
    var closed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var dashboard: ProtectedDashboard,
        var permit: SessionPermit,
        var rx: WatchReceiver[DiagnosticsSnapshot],
        var availability: AvailabilityReport,
        var event_prefix: String,
        max_events: Int,
        emitted: Int,
        closed: Bool,
    ):
        self.dashboard = dashboard^
        self.permit = permit^
        self.rx = rx^
        self.availability = availability^
        self.event_prefix = event_prefix^
        self.max_events = max_events
        self.emitted = emitted
        self.closed = closed

    def into_parts(
        deinit self,
    ) -> Tuple[
        ProtectedDashboard,
        SessionPermit,
        WatchReceiver[DiagnosticsSnapshot],
        AvailabilityReport,
        String,
        Int,
        Int,
        Bool,
    ]:
        return (
            self.dashboard^,
            self.permit^,
            self.rx^,
            self.availability^,
            self.event_prefix^,
            self.max_events,
            self.emitted,
            self.closed,
        )


struct _LiveDashSseState(Movable, UnsafeAuditedCapture):
    """Owned loop state for `iterate_with_storage`: holds `SessionPermit` and `WatchReceiver` until stream end.
    """

    var handle_inv: c_size_t
    var meta: _LiveDashSseMeta

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        handle_inv: c_size_t,
        var meta: _LiveDashSseMeta,
    ):
        self.handle_inv = handle_inv
        self.meta = meta^

    def into_parts(
        deinit self,
    ) -> Tuple[c_size_t, _LiveDashSseMeta]:
        return (self.handle_inv, self.meta^)


struct _LiveDashSendSignalsCap(Movable, UnsafeAuditedCapture):
    var signals_frame: AsgiBytes
    var meta: _LiveDashSseMeta

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, var signals_frame: AsgiBytes, var meta: _LiveDashSseMeta
    ):
        self.signals_frame = signals_frame^
        self.meta = meta^

    def into_parts(deinit self) -> Tuple[AsgiBytes, _LiveDashSseMeta]:
        return (self.signals_frame^, self.meta^)


def _reattach_live_state[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](
    var meta: _LiveDashSseMeta,
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: R,
) -> Effect[_LiveDashSseState, E, R]:
    var inv = _detach_http_inv(handle^)
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[_LiveDashSseState, E, R].refused(mem_err^, on_memory)
    return Effect[_LiveDashSseState, E, R].succeed_once[on_memory](
        _LiveDashSseState(inv, meta^), mem
    )


def _send_live_signals_chunk[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _LiveDashSendSignalsCap,
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: R,
) -> Effect[_LiveDashSseState, E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        handle^.abort()
        return Effect[_LiveDashSseState, E, R].refused(mem_err^, on_memory)
    var sig, meta = cap^.into_parts()
    return handle^.send_chunk[
        _LiveDashSseMeta,
        _LiveDashSseState,
        E,
        R,
        _reattach_live_state[E, R, on_memory],
    ](c, native_error, sig^, meta^)


def _emit_live_snapshot_frames[
    phase: Int,
    //,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var handle: HttpResponseHandle[phase, False, True],
    var meta: _LiveDashSseMeta,
    snap: DiagnosticsSnapshot,
    mut env: R,
) -> Effect[_LiveDashSseState, E, R] where (
    phase == HttpPhase.started or phase == HttpPhase.body_streaming
):
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        handle^.abort()
        return Effect[_LiveDashSseState, E, R].refused(mem_err^, on_memory)
    var event_id = meta.event_prefix + "-" + String(snap.version)
    var elements_frame: AsgiBytes
    var signals_frame: AsgiBytes
    try:
        elements_frame = meta.dashboard.render_sse_patch_elements(
            True,
            snap,
            meta.availability,
            env.asgi_payload_allocator(),
            StringSpan(event_id),
        )
        signals_frame = meta.dashboard.render_sse_patch_signals(
            True,
            snap,
            meta.availability,
            env.asgi_payload_allocator(),
            StringSpan(event_id),
        )
    except web_err:
        handle^.abort()
        if web_err.kind == WEB_ERR_MEMORY:
            var mcode = (
                web_err.memory_code if web_err.memory_code
                != 0 else MemoryError.BudgetExceeded
            )
            return Effect[_LiveDashSseState, E, R].refused(
                MemoryError(mcode), on_memory
            )
        var mem: PreparedMemory
        try:
            mem = env.memory().try_clone()
        except mem_err:
            return Effect[_LiveDashSseState, E, R].refused(mem_err^, on_memory)
        return Effect[_LiveDashSseState, E, R].fail_once[on_memory](
            native_error(AsgiError.invalid()), mem
        )
    meta.emitted += 1
    return handle^.send_chunk[
        _LiveDashSendSignalsCap,
        _LiveDashSseState,
        E,
        R,
        _send_live_signals_chunk[E, R, native_error, on_memory],
    ](c, native_error, elements_frame^, _LiveDashSendSignalsCap(signals_frame^, meta^))


struct _WatchNextResult(Movable, UnsafeAuditedCapture):
    var rx: WatchReceiver[DiagnosticsSnapshot]
    var snapshot: Optional[DiagnosticsSnapshot]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var rx: WatchReceiver[DiagnosticsSnapshot],
        var snapshot: Optional[DiagnosticsSnapshot],
    ):
        self.rx = rx^
        self.snapshot = snapshot^

    def into_parts(
        deinit self,
    ) -> Tuple[
        WatchReceiver[DiagnosticsSnapshot], Optional[DiagnosticsSnapshot]
    ]:
        return (self.rx^, self.snapshot^)


struct _WatchNextSnapshotOp[Err: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    """0%-idle-CPU `PendingOperation` parked directly on `effect.WatchReceiver.poll_changed`.
    """

    comptime A = _WatchNextResult
    comptime E = FailureReason[Self.Err]

    var rx: Optional[WatchReceiver[DiagnosticsSnapshot]]
    var done: Bool
    var interrupted: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(out self, var rx: WatchReceiver[DiagnosticsSnapshot]):
        self.rx = rx^
        self.done = False
        self.interrupted = False

    def request_interrupt(mut self):
        self.interrupted = True
        self.rx = None

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[_WatchNextResult, FailureReason[Self.Err]]]:
        if self.done:
            return None
        if self.interrupted or context.interrupted():
            self.done = True
            self.rx = None
            return Outcome[_WatchNextResult, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        if not self.rx:
            self.done = True
            return Outcome[_WatchNextResult, FailureReason[Self.Err]].failure(
                self.driver_lost()
            )
        var ready = self.rx.value().poll_changed(context)
        if not ready:
            return None
        self.done = True
        var outcome = ready.take()
        try:
            _ = outcome^.take()
            var rx_owned = self.rx.take()
            try:
                var view_opt = rx_owned.borrow_and_update()
                if case .some(view) = view_opt:
                    var snap = view.value()
                    return Outcome[
                        _WatchNextResult, FailureReason[Self.Err]
                    ].success(_WatchNextResult(rx_owned^, Optional(snap)))
                return Outcome[
                    _WatchNextResult, FailureReason[Self.Err]
                ].success(_WatchNextResult(rx_owned^, None))
            except mem_err:
                return Outcome[
                    _WatchNextResult, FailureReason[Self.Err]
                ].failure(
                    FailureReason[Self.Err].refused(
                        Refusal.from_memory(mem_err)
                    )
                )
        except werr:
            if werr.code == WatchError.Closed:
                var rx_owned = self.rx.take()
                return Outcome[
                    _WatchNextResult, FailureReason[Self.Err]
                ].success(_WatchNextResult(rx_owned^, None))
            if werr.code == WatchError.Interrupted:
                self.rx = None
                return Outcome[
                    _WatchNextResult, FailureReason[Self.Err]
                ].failure(FailureReason[Self.Err].interrupted())
            self.rx = None
            return Outcome[_WatchNextResult, FailureReason[Self.Err]].failure(
                self.driver_lost()
            )

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect(WatchError.DriverLost, "dashboard watch receiver lost")
        )


def _make_watch_next_op[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    var rx: WatchReceiver[DiagnosticsSnapshot], mut env: R, ctx: RunContext
) raises MemoryError -> _WatchNextSnapshotOp[Err]:
    _ = env
    _ = ctx
    return _WatchNextSnapshotOp[Err](rx^)


struct _LiveAfterWaitCap(Movable, UnsafeAuditedCapture):
    var handle_inv: c_size_t
    var dashboard: ProtectedDashboard
    var permit: SessionPermit
    var availability: AvailabilityReport
    var event_prefix: String
    var max_events: Int
    var emitted: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        handle_inv: c_size_t,
        var dashboard: ProtectedDashboard,
        var permit: SessionPermit,
        var availability: AvailabilityReport,
        var event_prefix: String,
        max_events: Int,
        emitted: Int,
    ):
        self.handle_inv = handle_inv
        self.dashboard = dashboard^
        self.permit = permit^
        self.availability = availability^
        self.event_prefix = event_prefix^
        self.max_events = max_events
        self.emitted = emitted

    def into_parts(
        deinit self,
    ) -> Tuple[
        c_size_t,
        ProtectedDashboard,
        SessionPermit,
        AvailabilityReport,
        String,
        Int,
        Int,
    ]:
        return (
            self.handle_inv,
            self.dashboard^,
            self.permit^,
            self.availability^,
            self.event_prefix^,
            self.max_events,
            self.emitted,
        )


def _live_sse_after_watch[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _LiveAfterWaitCap,
    var res: _WatchNextResult,
    mut env: R,
) -> Effect[
    _LiveDashSseState, E, R
]:
    var handle_inv, dashboard, permit, availability, event_prefix, max_events, emitted = (
        cap^.into_parts()
    )
    var rx, snap_opt = res^.into_parts()
    if case .some(snap) = snap_opt:
        var meta = _LiveDashSseMeta(
            dashboard^,
            permit^,
            rx^,
            availability^,
            event_prefix^,
            max_events,
            emitted,
            False,
        )
        var handle = HttpResponseHandle[HttpPhase.body_streaming, False, True](
            handle_inv
        )
        return _emit_live_snapshot_frames[E, R, native_error, on_memory](
            handle^, meta^, snap, env
        )
    # WatchSender closed cleanly: mark closed so iterate_with_storage terminates and finishes SSE.
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[_LiveDashSseState, E, R].refused(mem_err^, on_memory)
    var closed_meta = _LiveDashSseMeta(
        dashboard^,
        permit^,
        rx^,
        availability^,
        event_prefix^,
        max_events,
        emitted,
        True,
    )
    return Effect[_LiveDashSseState, E, R].succeed_once[on_memory](
        _LiveDashSseState(handle_inv, closed_meta^), mem
    )


def _live_sse_should_continue[
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable
](state: _LiveDashSseState, env: R) -> Bool:
    _ = env
    if state.meta.closed:
        return False
    if (
        state.meta.max_events > 0
        and state.meta.emitted >= state.meta.max_events
    ):
        return False
    return True


def _live_sse_step[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](var state: _LiveDashSseState, mut env: R) -> Effect[_LiveDashSseState, E, R]:
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[_LiveDashSseState, E, R].refused(mem_err^, on_memory)
    var handle_inv, meta = state^.into_parts()
    var dashboard, permit, rx, availability, event_prefix, max_events, emitted, closed = (
        meta^.into_parts()
    )
    _ = closed
    var wait_eff = Effect[
        _WatchNextResult, E, R
    ].pending_once_reason_with_storage[
        WatchReceiver[DiagnosticsSnapshot],
        _WatchNextSnapshotOp[E],
        _make_watch_next_op[E, R],
    ](
        c, rx^
    )
    return wait_eff^.flat_map_once_with_storage[
        _LiveAfterWaitCap,
        _LiveDashSseState,
        _live_sse_after_watch[E, R, native_error, on_memory],
    ](
        c,
        _LiveAfterWaitCap(
            handle_inv,
            dashboard^,
            permit^,
            availability^,
            event_prefix^,
            max_events,
            emitted,
        ),
    )


def _live_sse_after_start[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var meta: _LiveDashSseMeta,
    var handle: HttpResponseHandle[HttpPhase.started, False, True],
    mut env: R,
) -> Effect[_LiveDashSseState, E, R]:
    var initial_snap_opt: Optional[DiagnosticsSnapshot]
    try:
        var view_opt = meta.rx.borrow_and_update()
        if case .some(view) = view_opt:
            initial_snap_opt = Optional(view.value())
        else:
            initial_snap_opt = None
    except mem_err:
        handle^.abort()
        return Effect[_LiveDashSseState, E, R].refused(mem_err^, on_memory)
    if case .some(snap) = initial_snap_opt:
        return _emit_live_snapshot_frames[E, R, native_error, on_memory](
            handle^, meta^, snap, env
        )
    var inv = _detach_http_inv(handle^)
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[_LiveDashSseState, E, R].refused(mem_err^, on_memory)
    return Effect[_LiveDashSseState, E, R].succeed_once[on_memory](
        _LiveDashSseState(inv, meta^), mem
    )


def _live_sse_finish[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var unused: Int,
    var state: _LiveDashSseState,
    mut env: R,
) -> Effect[
    HttpResponseHandle[HttpPhase.complete, False, True], E, R
]:
    _ = unused
    var c: EffectConstruction[E, R]
    try:
        c = EffectConstruction[E, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[
            HttpResponseHandle[HttpPhase.complete, False, True], E, R
        ].refused(mem_err^, on_memory)
    var handle_inv, meta = state^.into_parts()
    # Explicitly release SessionPermit and WatchReceiver before closing stream.
    _ = meta^
    var handle = HttpResponseHandle[HttpPhase.body_streaming, False, True](
        handle_inv
    )
    return finish_datastar_sse[E, R](
        handle^, c, native_error, AsgiBytes.empty()
    )


def stream_dashboard_live_sse[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    dashboard: ProtectedDashboard,
    operator_authorized: Bool,
    sampler: RuntimeSampler,
    availability: AvailabilityReport,
    var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
    construction: EffectConstruction[E, R],
    max_events: Int,
    event_prefix: StringSpan,
) raises WebError -> Effect[
    HttpResponseHandle[HttpPhase.complete, False, True], E, R
]:
    """Stream live continuous Datastar SSE updates subscribed to `RuntimeSampler.subscribe()` (`effect.WatchReceiver`).

    - Enforces `operator_authorized` AND acquires a bounded `SessionPermit` held for the full stream lifetime.
    - Immediately pushes the current snapshot, then parks at 0% idle CPU on `WatchReceiver.poll_changed`
      via `effect.core.iteration.iterate_with_storage` (O(1) constant memory regardless of event count).
    - Terminates cleanly when `max_events > 0` updates have been emitted (`max_events == 0` streams until
      sender closure or client disconnect), the sampler's `WatchSender` closes, the client disconnects,
      or `RunContext` is cancelled — releasing `SessionPermit` and `WatchReceiver` with zero leaks.
    """
    if max_events < 0:
        handle^.abort()
        raise WebError.configuration(
            String("stream_dashboard_live_sse max_events cannot be negative")
        )
    var permit: SessionPermit
    try:
        permit = dashboard.acquire_live_session(operator_authorized)
    except web_err:
        handle^.abort()
        raise web_err^
    var rx: WatchReceiver[DiagnosticsSnapshot]
    var dash_clone: ProtectedDashboard
    try:
        rx = sampler.subscribe()
        dash_clone = dashboard.try_clone()
    except mem_err:
        handle^.abort()
        raise WebError.memory(mem_err)
    var initial_meta = _LiveDashSseMeta(
        dash_clone^,
        permit^,
        rx^,
        availability.copy(),
        String(event_prefix),
        max_events,
        0,
        False,
    )
    var initial_state_eff = start_datastar_sse[
        _LiveDashSseMeta,
        _LiveDashSseState,
        E,
        R,
        _live_sse_after_start[E, R, native_error, on_memory],
    ](handle^, construction, native_error, initial_meta^)
    var looped = iterate_with_storage[
        _LiveDashSseState,
        E,
        R,
        _live_sse_should_continue[R],
        _live_sse_step[E, R, native_error, on_memory],
    ](construction, initial_state_eff^)
    return looped^.flat_map_once_with_storage[
        Int,
        HttpResponseHandle[HttpPhase.complete, False, True],
        _live_sse_finish[E, R, native_error, on_memory],
    ](construction, 0)
