"""100% pure-Mojo operational availability probes & 6-path handler (0 FFI hops).

Mirrors `crates/effect_server_web/src/availability.rs`:
- Distinct `PROBE_ROLE_READINESS`, `PROBE_ROLE_HEALTH`, `PROBE_ROLE_LIVENESS`
- Explicit positive `ProbeDeadlines` (per-probe & overall) preserving completed observations
- Composable live `Effect[Bool, E, R]` probes backed by `effect.time.Clock`, `effect.time.timeout`,
  `effect.time.SleepingClock` + `race_effects_with_storage`, and `effect.runtime.traversal.all_concurrent`
- Safe redacted JSON rendering into consumer's `RegionAllocator` (never leaks secrets or raw errors)
- Canonical 6 operational paths: `/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`
  returning HTTP `200 OK` when viable/ready and `503 Service Unavailable` when unready/degraded.
"""

from std.collections.string import StringSpan
from effect import (
    Defect,
    Duration,
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    Finalization,
    HasClock,
    HasMAXTaskProvider,
    HasMemory,
    HasTaskEnvironment,
    MemoryError,
    PreparedMemory,
    PreparedScopedExecution,
    PreparedValues,
    ProviderFailure,
    Refusal,
    RegionAllocation,
    RegionAllocator,
    ScheduledEnvironment,
    SharedScope,
    SleepingClock,
    all_concurrent,
    clock_now,
    sleep_with_storage,
    timeout,
)
from effect.runtime import PositiveWidth
from effect.runtime.effect_race import race_effects_with_storage
from effect.time import HasPreparedClock
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.encoding.owned import EncodingBytes
from effect.schema.owned_writer import JsonWriter
from effect.schema.writer_state import JsonWriterPolicy
from asgi import (
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiBytes,
    AsgiError,
    AsgiQuickReply,
    AsgiScope,
    CAsgiQuickReply,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HeaderBuf,
    asgi_send_http_complete,
)
from .admission import Maintenance
from .errors import WEB_ERR_MEMORY, WebError

comptime PROBE_ROLE_READINESS = UInt8(0)
comptime PROBE_ROLE_HEALTH = UInt8(1)
comptime PROBE_ROLE_LIVENESS = UInt8(2)

comptime SIGNAL_AVAILABLE = UInt8(0)
comptime SIGNAL_UNAVAILABLE = UInt8(1)
comptime SIGNAL_TIMED_OUT = UInt8(2)
# Exact JSON depth for `{..., "signals": [{"name": ..., "required": ..., "state": ...}]}`:
# root object (1) -> signals array (2) -> signal object (3) -> scalar field value (4).
comptime _AVAILABILITY_JSON_DEPTH = 4


def probe_role_name(role: UInt8) -> StaticString:
    if role == PROBE_ROLE_READINESS:
        return "readiness"
    if role == PROBE_ROLE_HEALTH:
        return "health"
    return "liveness"


def signal_state_name(state: UInt8) -> StaticString:
    if state == SIGNAL_AVAILABLE:
        return "available"
    if state == SIGNAL_UNAVAILABLE:
        return "unavailable"
    return "timed_out"


def match_operational_path(path: StringSpan) -> Optional[UInt8]:
    """Map all 6 canonical operational paths to their exact `ProbeRole`."""
    if path == "/health" or path == "/healthz":
        return PROBE_ROLE_HEALTH
    if path == "/ready" or path == "/readyz":
        return PROBE_ROLE_READINESS
    if path == "/live" or path == "/livez":
        return PROBE_ROLE_LIVENESS
    return None


@fieldwise_init
struct ProbeDeadlines(
    Copyable, Equatable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit positive per-probe and overall collection deadlines in milliseconds.
    """

    var per_probe_ms: Int
    var overall_ms: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def create(per_probe_ms: Int, overall_ms: Int) raises WebError -> Self:
        if per_probe_ms <= 0 or overall_ms <= 0:
            raise WebError.availability(
                String("ProbeDeadlines per_probe_ms and overall_ms must be > 0")
            )
        return Self(per_probe_ms, overall_ms)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.per_probe_ms == other.per_probe_ms
            and self.overall_ms == other.overall_ms
        )


struct ProbeResult(Copyable, Movable, UnsafeAuditedCapture):
    """Safe redacted signal report (provider details/errors are strictly excluded).
    """

    var name: String
    var role: UInt8
    var required: Bool
    var state: UInt8

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var name: String,
        role: UInt8,
        required: Bool,
        state: UInt8,
    ):
        self.name = name^
        self.role = role
        self.required = required
        self.state = state

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.role = copy.role
        self.required = copy.required
        self.state = copy.state


struct AvailabilityReport(Copyable, Movable, UnsafeAuditedCapture):
    """Finite safe availability summary for one operational role."""

    var service: String
    var role: UInt8
    var accepting_traffic: Bool
    var degraded: Bool
    var signals: List[ProbeResult]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var service: String,
        role: UInt8,
        accepting_traffic: Bool,
        degraded: Bool,
        var signals: List[ProbeResult],
    ):
        self.service = service^
        self.role = role
        self.accepting_traffic = accepting_traffic
        self.degraded = degraded
        self.signals = signals^

    def __init__(out self, *, copy: Self):
        self.service = copy.service.copy()
        self.role = copy.role
        self.accepting_traffic = copy.accepting_traffic
        self.degraded = copy.degraded
        self.signals = copy.signals.copy()

    def http_status(self) -> Int:
        return 200 if self.accepting_traffic else 503


def _is_valid_probe_name(name: StringSpan) -> Bool:
    var b = name.as_bytes()
    if len(b) == 0:
        return False
    for i in range(len(b)):
        if b[i] < UInt8(0x20) or b[i] == UInt8(0x7F):
            return False
    return True


def render_availability_json(
    report: AvailabilityReport,
    max_output_bytes: Int,
    control_memory: PreparedMemory,
) raises WebError -> String:
    """Render safe redacted availability JSON via `effect.schema.JsonWriter`."""
    if max_output_bytes <= 0:
        raise WebError.availability(
            String("render_availability_json max_output_bytes must be > 0")
        )
    var writer: JsonWriter
    try:
        writer = JsonWriter.new(
            JsonWriterPolicy(max_output_bytes, _AVAILABILITY_JSON_DEPTH),
            control_memory,
        )
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.response_limit(max_output_bytes, max_output_bytes + 1)
    write_availability_json(report, writer)
    var output: EncodingBytes
    try:
        output = writer^.finish()
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.response_limit(max_output_bytes, max_output_bytes + 1)
    var raw = output.as_slice()
    if len(raw) > max_output_bytes:
        raise WebError.response_limit(max_output_bytes, len(raw))
    return String(StringSpan(unsafe_from_utf8=raw))


def write_availability_json(
    report: AvailabilityReport, mut writer: JsonWriter
) raises WebError:
    """Write safe redacted availability JSON directly into an `effect.schema.JsonWriter`.
    """
    try:
        writer.begin_object()
        writer.property(StringSpan("service"))
        writer.string(StringSpan(report.service))
        writer.property(StringSpan("role"))
        writer.string(StringSpan(probe_role_name(report.role)))
        writer.property(StringSpan("status"))
        if report.accepting_traffic and not report.degraded:
            writer.string(StringSpan("ok"))
        elif report.accepting_traffic:
            writer.string(StringSpan("degraded"))
        else:
            writer.string(StringSpan("unavailable"))
        writer.property(StringSpan("accepting_traffic"))
        writer.boolean(report.accepting_traffic)
        writer.property(StringSpan("degraded"))
        writer.boolean(report.degraded)
        writer.property(StringSpan("signals"))
        writer.begin_array()
        for i in range(len(report.signals)):
            writer.begin_object()
            writer.property(StringSpan("name"))
            writer.string(StringSpan(report.signals[i].name))
            writer.property(StringSpan("required"))
            writer.boolean(report.signals[i].required)
            writer.property(StringSpan("state"))
            writer.string(
                StringSpan(signal_state_name(report.signals[i].state))
            )
            writer.end_object()
        writer.end_array()
        writer.end_object()
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.response_limit(
            writer.policy().bytes, writer.policy().bytes + 1
        )


def render_availability_asgi_bytes(
    report: AvailabilityReport,
    payload_allocator: RegionAllocator,
    max_output_bytes: Int,
) raises WebError -> AsgiBytes:
    """Render safe redacted availability JSON via `effect.schema.JsonWriter` into zero-copy `AsgiBytes`.
    """
    if max_output_bytes <= 0:
        raise WebError.availability(
            String(
                "render_availability_asgi_bytes max_output_bytes must be > 0"
            )
        )
    var writer: JsonWriter
    try:
        writer = JsonWriter.new(
            JsonWriterPolicy(max_output_bytes, _AVAILABILITY_JSON_DEPTH),
            payload_allocator.memory(),
        )
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.response_limit(max_output_bytes, max_output_bytes + 1)
    write_availability_json(report, writer)
    var output: EncodingBytes
    try:
        output = writer^.finish()
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.response_limit(max_output_bytes, max_output_bytes + 1)
    var raw = output.as_slice()
    var output_len = len(raw)
    if output_len > max_output_bytes:
        raise WebError.response_limit(max_output_bytes, output_len)
    if output_len == 0:
        return AsgiBytes.empty()
    try:
        return AsgiBytes.copy_from_bytes(payload_allocator, raw)
    except mem_err:
        raise WebError.memory(mem_err)


# ---------------------------------------------------------------------------
# Live Effect-Based Operational Probes (`Effect[Bool, E, R]`)
# ---------------------------------------------------------------------------


struct LiveProbe[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Named live operational probe backed by a lazy `Effect[Bool, E, R]`."""

    var name: String
    var role: UInt8
    var required: Bool
    var sample: Effect[Bool, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var name: String,
        role: UInt8,
        required: Bool,
        var sample: Effect[Bool, Self.E, Self.R],
    ) raises WebError:
        if not _is_valid_probe_name(StringSpan(name)):
            raise WebError.availability(String("invalid live probe name"))
        if role > PROBE_ROLE_LIVENESS:
            raise WebError.availability(String("invalid live probe role"))
        self.name = name^
        self.role = role
        self.required = required
        self.sample = sample^

    def into_parts(
        deinit self,
    ) -> Tuple[String, UInt8, Bool, Effect[Bool, Self.E, Self.R]]:
        return (self.name^, self.role, self.required, self.sample^)


def _classify_probe_exit[
    E: Movable & Deinitable,
    OutE: Movable & Deinitable,
](cap: Int, var exit: Exit[Bool, E]) -> Exit[UInt8, OutE]:
    """Fold a live probe exit into a redacted signal state while preserving runtime reasons.
    """
    _ = cap
    try:
        var ok = exit^.take()
        return Exit[UInt8, OutE].success(
            SIGNAL_AVAILABLE if ok else SIGNAL_UNAVAILABLE
        )
    except reason:
        if reason.is_expected():
            _ = reason^
            return Exit[UInt8, OutE].success(SIGNAL_UNAVAILABLE)
        if reason.is_interrupted():
            _ = reason^
            return Exit[UInt8, OutE].failure(FailureReason[OutE].interrupted())
        try:
            var defect = reason^.take_defect()
            return Exit[UInt8, OutE].failure(
                FailureReason[OutE].defected(defect^)
            )
        except other_reason:

            def _on_exp(e: E) -> Exit[UInt8, OutE]:
                return Exit[UInt8, OutE].success(SIGNAL_UNAVAILABLE)

            def _on_ref(r: Refusal) -> Exit[UInt8, OutE]:
                return Exit[UInt8, OutE].failure(
                    FailureReason[OutE].refused(
                        Refusal(
                            r.requested_bytes,
                            r.available_bytes,
                            r.alignment,
                            r.code,
                        )
                    )
                )

            def _on_int() -> Exit[UInt8, OutE]:
                return Exit[UInt8, OutE].failure(
                    FailureReason[OutE].interrupted()
                )

            def _on_prov(pf: ProviderFailure) -> Exit[UInt8, OutE]:
                _ = pf
                return Exit[UInt8, OutE].success(SIGNAL_UNAVAILABLE)

            def _on_def(d: Defect) -> Exit[UInt8, OutE]:
                return Exit[UInt8, OutE].failure(
                    FailureReason[OutE].defected(Defect(d.code, "probe defect"))
                )

            def _on_fin(f: Finalization[E]) -> Exit[UInt8, OutE]:
                if f.primary.is_interrupted():
                    return Exit[UInt8, OutE].failure(
                        FailureReason[OutE].interrupted()
                    )
                return Exit[UInt8, OutE].success(SIGNAL_UNAVAILABLE)

            return other_reason.visit(
                _on_exp, _on_ref, _on_int, _on_prov, _on_def, _on_fin
            )


struct _LiveProbeFinishCap(Movable, UnsafeAuditedCapture):
    var name: String
    var role: UInt8
    var required: Bool
    var started_at: Duration
    var deadline_ms: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var name: String,
        role: UInt8,
        required: Bool,
        started_at: Duration,
        deadline_ms: Int,
    ):
        self.name = name^
        self.role = role
        self.required = required
        self.started_at = started_at
        self.deadline_ms = deadline_ms

    def into_parts(deinit self) -> Tuple[String, UInt8, Bool, Duration, Int]:
        return (
            self.name^,
            self.role,
            self.required,
            self.started_at,
            self.deadline_ms,
        )


struct _LiveProbeStartCap[
    E: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var probe: LiveProbe[Self.E, Self.R]
    var deadline_ms: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self, var probe: LiveProbe[Self.E, Self.R], deadline_ms: Int
    ):
        self.probe = probe^
        self.deadline_ms = deadline_ms

    def into_parts(deinit self) -> Tuple[LiveProbe[Self.E, Self.R], Int]:
        return (self.probe^, self.deadline_ms)


def _elapsed_ms_since(now: Duration, start: Duration) -> UInt64:
    try:
        return now.checked_sub(start).as_milliseconds()
    except sched_err:
        _ = sched_err
        return UInt64(0)


def _finish_live_probe[
    OutE: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> OutE,
](var cap: _LiveProbeFinishCap, var raw_state: UInt8, mut env: R) -> Effect[
    ProbeResult, OutE, R
]:
    var name, role, required, started_at, deadline_ms = cap^.into_parts()
    var elapsed = _elapsed_ms_since(env.clock().now(), started_at)
    var final_state = raw_state
    if deadline_ms > 0 and elapsed > UInt64(deadline_ms):
        final_state = SIGNAL_TIMED_OUT
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[ProbeResult, OutE, R].refused(mem_err^, on_memory)
    return Effect[ProbeResult, OutE, R].succeed_once[on_memory](
        ProbeResult(name^, role, required, final_state), mem
    )


def _run_live_probe_after_clock[
    E: Movable & Deinitable,
    OutE: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> OutE,
](
    var cap: _LiveProbeStartCap[E, R], var started_at: Duration, mut env: R
) -> Effect[ProbeResult, OutE, R]:
    var probe, deadline_ms = cap^.into_parts()
    var name, role, required, sample = probe^.into_parts()
    var c: EffectConstruction[OutE, R]
    try:
        c = EffectConstruction[OutE, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[ProbeResult, OutE, R].refused(mem_err^, on_memory)
    var folded = sample^.fold_exit_with_storage[
        Int, UInt8, OutE, _classify_probe_exit[E, OutE]
    ](c, 0)
    return folded^.flat_map_once_with_storage[
        _LiveProbeFinishCap,
        ProbeResult,
        _finish_live_probe[OutE, R, on_memory],
    ](
        c,
        _LiveProbeFinishCap(name^, role, required, started_at, deadline_ms),
    )


def _evaluate_probe_effect_checked[
    E: Movable & Deinitable,
    OutE: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> OutE,
](
    construction: EffectConstruction[OutE, R],
    var probe: LiveProbe[E, R],
    deadline_ms: Int,
) -> Effect[ProbeResult, OutE, R]:
    var mem: PreparedMemory
    try:
        mem = construction.memory().try_clone()
    except mem_err:
        return Effect[ProbeResult, OutE, R].construction_refused(
            construction, mem_err^
        )
    var now_eff = clock_now[R, OutE, on_memory](mem)
    return now_eff^.flat_map_once_with_storage[
        _LiveProbeStartCap[E, R],
        ProbeResult,
        _run_live_probe_after_clock[E, OutE, R, on_memory],
    ](construction, _LiveProbeStartCap[E, R](probe^, deadline_ms))


def evaluate_probe_effect[
    E: Movable & Deinitable,
    OutE: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> OutE,
](
    construction: EffectConstruction[OutE, R],
    var probe: LiveProbe[E, R],
    deadline_ms: Int,
) raises WebError -> Effect[ProbeResult, OutE, R]:
    """Evaluate a live `Effect[Bool, E, R]` probe measured against `effect.time.Clock`.

    Rejects non-positive `deadline_ms` with `WebError.availability` (zero silent clamps).
    Never leaks raw probe error details: expected `E` and `ProviderFailure` redact to
    `SIGNAL_UNAVAILABLE`; exceeding `deadline_ms` classifies as `SIGNAL_TIMED_OUT`;
    `Interrupted`, `Refusal`, and `Defect` propagate intact.
    """
    if deadline_ms <= 0:
        _ = probe^
        raise WebError.availability(
            String("evaluate_probe_effect deadline_ms must be > 0")
        )
    return _evaluate_probe_effect_checked[E, OutE, R, on_memory](
        construction, probe^, deadline_ms
    )


struct _TimedProbeErr(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var timed_out: Bool
    var mem_code: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, timed_out: Bool, mem_code: Int = 0):
        self.timed_out = timed_out
        self.mem_code = mem_code

    @staticmethod
    def expired() -> Self:
        return Self(True, 0)

    @staticmethod
    def failed() -> Self:
        return Self(False, 0)

    @staticmethod
    def from_memory(err: MemoryError) -> Self:
        return Self(False, err.code)


def _wrap_probe_for_timeout[
    E: Movable & Deinitable
](cap: Int, var exit: Exit[Bool, E]) -> Exit[Bool, _TimedProbeErr]:
    _ = cap
    try:
        return Exit[Bool, _TimedProbeErr].success(exit^.take())
    except reason:
        if reason.is_expected():
            _ = reason^
            return Exit[Bool, _TimedProbeErr].failure(
                FailureReason[_TimedProbeErr].expected(_TimedProbeErr.failed())
            )
        if reason.is_interrupted():
            _ = reason^
            return Exit[Bool, _TimedProbeErr].failure(
                FailureReason[_TimedProbeErr].interrupted()
            )
        try:
            var defect = reason^.take_defect()
            return Exit[Bool, _TimedProbeErr].failure(
                FailureReason[_TimedProbeErr].defected(defect^)
            )
        except other_reason:

            def _on_exp(e: E) -> Exit[Bool, _TimedProbeErr]:
                return Exit[Bool, _TimedProbeErr].failure(
                    FailureReason[_TimedProbeErr].expected(
                        _TimedProbeErr.failed()
                    )
                )

            def _on_ref(r: Refusal) -> Exit[Bool, _TimedProbeErr]:
                return Exit[Bool, _TimedProbeErr].failure(
                    FailureReason[_TimedProbeErr].refused(
                        Refusal(
                            r.requested_bytes,
                            r.available_bytes,
                            r.alignment,
                            r.code,
                        )
                    )
                )

            def _on_int() -> Exit[Bool, _TimedProbeErr]:
                return Exit[Bool, _TimedProbeErr].failure(
                    FailureReason[_TimedProbeErr].interrupted()
                )

            def _on_prov(pf: ProviderFailure) -> Exit[Bool, _TimedProbeErr]:
                _ = pf
                return Exit[Bool, _TimedProbeErr].failure(
                    FailureReason[_TimedProbeErr].expected(
                        _TimedProbeErr.failed()
                    )
                )

            def _on_def(d: Defect) -> Exit[Bool, _TimedProbeErr]:
                return Exit[Bool, _TimedProbeErr].failure(
                    FailureReason[_TimedProbeErr].defected(
                        Defect(d.code, "probe defect")
                    )
                )

            def _on_fin(f: Finalization[E]) -> Exit[Bool, _TimedProbeErr]:
                if f.primary.is_interrupted():
                    return Exit[Bool, _TimedProbeErr].failure(
                        FailureReason[_TimedProbeErr].interrupted()
                    )
                return Exit[Bool, _TimedProbeErr].failure(
                    FailureReason[_TimedProbeErr].expected(
                        _TimedProbeErr.failed()
                    )
                )

            return other_reason.visit(
                _on_exp, _on_ref, _on_int, _on_prov, _on_def, _on_fin
            )


struct _ProbeMetaCap(Movable, UnsafeAuditedCapture):
    var name: String
    var role: UInt8
    var required: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var name: String, role: UInt8, required: Bool):
        self.name = name^
        self.role = role
        self.required = required


def _classify_timed_probe_state[
    OutE: Movable & Deinitable
](var exit: Exit[Bool, _TimedProbeErr]) -> Exit[UInt8, OutE]:
    try:
        var ok = exit^.take()
        return Exit[UInt8, OutE].success(
            SIGNAL_AVAILABLE if ok else SIGNAL_UNAVAILABLE
        )
    except reason:
        if reason.is_expected():
            try:
                var te = reason^.take_expected()
                if te.timed_out:
                    return Exit[UInt8, OutE].success(SIGNAL_TIMED_OUT)
                if te.mem_code != 0:
                    return Exit[UInt8, OutE].failure(
                        FailureReason[OutE].refused(
                            Refusal.from_memory(MemoryError(te.mem_code))
                        )
                    )
                return Exit[UInt8, OutE].success(SIGNAL_UNAVAILABLE)
            except untouched:
                _ = untouched^
                return Exit[UInt8, OutE].success(SIGNAL_UNAVAILABLE)
        if reason.is_interrupted():
            _ = reason^
            return Exit[UInt8, OutE].failure(FailureReason[OutE].interrupted())
        try:
            var defect = reason^.take_defect()
            return Exit[UInt8, OutE].failure(
                FailureReason[OutE].defected(defect^)
            )
        except other_reason:

            def _on_exp(e: _TimedProbeErr) -> Exit[UInt8, OutE]:
                return Exit[UInt8, OutE].success(
                    SIGNAL_TIMED_OUT if e.timed_out else SIGNAL_UNAVAILABLE
                )

            def _on_ref(r: Refusal) -> Exit[UInt8, OutE]:
                return Exit[UInt8, OutE].failure(
                    FailureReason[OutE].refused(
                        Refusal(
                            r.requested_bytes,
                            r.available_bytes,
                            r.alignment,
                            r.code,
                        )
                    )
                )

            def _on_int() -> Exit[UInt8, OutE]:
                return Exit[UInt8, OutE].failure(
                    FailureReason[OutE].interrupted()
                )

            def _on_prov(pf: ProviderFailure) -> Exit[UInt8, OutE]:
                _ = pf
                return Exit[UInt8, OutE].success(SIGNAL_UNAVAILABLE)

            def _on_def(d: Defect) -> Exit[UInt8, OutE]:
                return Exit[UInt8, OutE].failure(
                    FailureReason[OutE].defected(Defect(d.code, "probe defect"))
                )

            def _on_fin(
                f: Finalization[_TimedProbeErr],
            ) -> Exit[UInt8, OutE]:
                if f.primary.is_interrupted():
                    return Exit[UInt8, OutE].failure(
                        FailureReason[OutE].interrupted()
                    )
                return Exit[UInt8, OutE].success(SIGNAL_UNAVAILABLE)

            return other_reason.visit(
                _on_exp, _on_ref, _on_int, _on_prov, _on_def, _on_fin
            )


def _classify_timed_probe_exit[
    OutE: Movable & Deinitable
](meta: _ProbeMetaCap, var exit: Exit[Bool, _TimedProbeErr]) -> Exit[
    ProbeResult, OutE
]:
    var classified = _classify_timed_probe_state[OutE](exit^)
    try:
        var state = classified^.take()
        return Exit[ProbeResult, OutE].success(
            ProbeResult(meta.name.copy(), meta.role, meta.required, state)
        )
    except reason:
        return Exit[ProbeResult, OutE].failure(reason^)


def evaluate_probe_with_timeout_effect[
    E: Movable & Deinitable,
    OutE: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
](
    construction: EffectConstruction[OutE, R],
    var probe: LiveProbe[E, R],
    deadline_ms: Int,
) raises WebError -> Effect[ProbeResult, OutE, R]:
    """Evaluate a live probe with proactive `effect.time.timeout` cancellation.

    Rejects non-positive `deadline_ms` with `WebError.availability` (zero silent clamps).
    """
    if deadline_ms <= 0:
        _ = probe^
        raise WebError.availability(
            String("evaluate_probe_with_timeout_effect deadline_ms must be > 0")
        )
    var name, role, required, sample = probe^.into_parts()
    var timeout_c: EffectConstruction[_TimedProbeErr, R]
    var mem: PreparedMemory
    try:
        timeout_c = EffectConstruction[_TimedProbeErr, R](
            construction.memory().try_clone(), _TimedProbeErr.from_memory
        )
        mem = construction.memory().try_clone()
    except mem_err:
        return Effect[ProbeResult, OutE, R].construction_refused(
            construction, mem_err^
        )
    var mapped = sample^.fold_exit_with_storage[
        Int, Bool, _TimedProbeErr, _wrap_probe_for_timeout[E]
    ](timeout_c, 0)
    var timed: Effect[Bool, _TimedProbeErr, R]
    try:
        timed = timeout[
            Bool,
            _TimedProbeErr,
            R,
            _TimedProbeErr.expired,
            _TimedProbeErr.from_memory,
        ](mapped^, Duration.from_milliseconds(UInt64(deadline_ms)), mem)
    except mem_err:
        return Effect[ProbeResult, OutE, R].construction_refused(
            construction, mem_err^
        )
    return timed^.fold_exit_with_storage[
        _ProbeMetaCap, ProbeResult, OutE, _classify_timed_probe_exit[OutE]
    ](construction, _ProbeMetaCap(name^, role, required))


def _return_timed_out_signal(cap: Int, var tick: NoneType) -> UInt8:
    _ = cap
    _ = tick
    return SIGNAL_TIMED_OUT


def _wrap_signal_as_result(
    meta: _ProbeMetaCap, var state: UInt8
) -> ProbeResult:
    return ProbeResult(meta.name.copy(), meta.role, meta.required, state)


def evaluate_probe_with_sleep_race_effect[
    E: Movable & Deinitable,
    OutE: Movable & Deinitable,
    R: HasClock & HasTaskEnvironment & HasMAXTaskProvider & Deinitable,
](
    construction: EffectConstruction[OutE, R],
    scope: SharedScope[OutE],
    var probe: LiveProbe[E, R],
    deadline_ms: Int,
) raises WebError -> Effect[ProbeResult, OutE, R] where conforms_to(
    R.ClockType, SleepingClock
):
    """Race a live probe against `SleepingClock` (`TokioSleepingClock` / `PreparedSleepClock`).

    Rejects non-positive `deadline_ms` with `WebError.availability` (zero silent clamps).
    Proactively interrupts hung probes using `effect.runtime.effect_race.race_effects_with_storage`.
    """
    if deadline_ms <= 0:
        _ = probe^
        raise WebError.availability(
            String(
                "evaluate_probe_with_sleep_race_effect deadline_ms must be > 0"
            )
        )
    var name, role, required, sample = probe^.into_parts()
    var probe_sig = sample^.fold_exit_with_storage[
        Int, UInt8, OutE, _classify_probe_exit[E, OutE]
    ](construction, 0)
    var timer_sig = sleep_with_storage[R, OutE](
        construction, Duration.from_milliseconds(UInt64(deadline_ms))
    ).map_with_storage[Int, UInt8, _return_timed_out_signal](construction, 0)
    var raced = race_effects_with_storage[UInt8, OutE, R](
        construction, scope, probe_sig^, timer_sig^
    )
    return raced^.map_with_storage[
        _ProbeMetaCap, ProbeResult, _wrap_signal_as_result
    ](construction, _ProbeMetaCap(name^, role, required))


struct _ConcurrentReportCap(Movable, UnsafeAuditedCapture):
    var service: String
    var role: UInt8
    var traffic_ready: Bool
    var overall_ms: Int
    var started_at: Duration

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var service: String,
        role: UInt8,
        traffic_ready: Bool,
        overall_ms: Int,
        started_at: Duration,
    ):
        self.service = service^
        self.role = role
        self.traffic_ready = traffic_ready
        self.overall_ms = overall_ms
        self.started_at = started_at

    def into_parts(deinit self) -> Tuple[String, UInt8, Bool, Int, Duration]:
        return (
            self.service^,
            self.role,
            self.traffic_ready,
            self.overall_ms,
            self.started_at,
        )


def _assemble_report_from_signals(
    var service: String,
    role: UInt8,
    traffic_ready: Bool,
    var signals: List[ProbeResult],
) -> AvailabilityReport:
    var required_ok = True
    var degraded = False
    for i in range(len(signals)):
        if signals[i].state != SIGNAL_AVAILABLE:
            degraded = True
            if signals[i].required:
                required_ok = False
    var accepting = required_ok
    if role == PROBE_ROLE_READINESS:
        if not traffic_ready:
            accepting = False
            degraded = True
        if len(signals) == 0:
            accepting = False
            degraded = True
    return AvailabilityReport(service^, role, accepting, degraded, signals^)


def _finish_concurrent_probes[
    OutE: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
    on_memory: def(MemoryError) thin -> OutE,
](
    var cap: _ConcurrentReportCap,
    var results: PreparedValues[ProbeResult],
    mut env: R,
) -> Effect[AvailabilityReport, OutE, R]:
    var service, role, traffic_ready, overall_ms, started_at = cap^.into_parts()
    var elapsed = _elapsed_ms_since(env.clock().now(), started_at)
    var exceeded_overall = overall_ms > 0 and elapsed > UInt64(overall_ms)
    var signals = List[ProbeResult]()
    while True:
        var next_item = results.pop_front()
        guard case .some(var res) = next_item^ else:
            break
        if exceeded_overall and res.state == SIGNAL_AVAILABLE:
            res.state = SIGNAL_TIMED_OUT
        signals.append(res^)
    var report = _assemble_report_from_signals(
        service^, role, traffic_ready, signals^
    )
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[AvailabilityReport, OutE, R].refused(mem_err^, on_memory)
    return Effect[AvailabilityReport, OutE, R].succeed_once[on_memory](
        report^, mem
    )


struct _ConcurrentStartCap[
    OutE: Movable & Deinitable,
    R: HasClock & HasMemory & HasMAXTaskProvider & Deinitable,
](Movable, UnsafeAuditedCapture):
    var service: String
    var role: UInt8
    var traffic_ready: Bool
    var overall_ms: Int
    var execution: PreparedScopedExecution[Self.OutE]
    var width: PositiveWidth
    var probe_effects: PreparedValues[Effect[ProbeResult, Self.OutE, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.OutE]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var service: String,
        role: UInt8,
        traffic_ready: Bool,
        overall_ms: Int,
        var execution: PreparedScopedExecution[Self.OutE],
        width: PositiveWidth,
        var probe_effects: PreparedValues[
            Effect[ProbeResult, Self.OutE, Self.R]
        ],
    ):
        self.service = service^
        self.role = role
        self.traffic_ready = traffic_ready
        self.overall_ms = overall_ms
        self.execution = execution^
        self.width = width
        self.probe_effects = probe_effects^

    def into_parts(
        deinit self,
    ) -> Tuple[
        String,
        UInt8,
        Bool,
        Int,
        PreparedScopedExecution[Self.OutE],
        PositiveWidth,
        PreparedValues[Effect[ProbeResult, Self.OutE, Self.R]],
    ]:
        return (
            self.service^,
            self.role,
            self.traffic_ready,
            self.overall_ms,
            self.execution^,
            self.width,
            self.probe_effects^,
        )


def _run_concurrent_probes_after_clock[
    OutE: Movable & Deinitable,
    R: HasClock & HasMemory & HasMAXTaskProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    on_memory: def(MemoryError) thin -> OutE,
](
    var cap: _ConcurrentStartCap[OutE, R],
    var started_at: Duration,
    mut env: R,
) -> Effect[AvailabilityReport, OutE, R]:
    var service, role, traffic_ready, overall_ms, execution, width, probe_effects = (
        cap^.into_parts()
    )
    var c: EffectConstruction[OutE, R]
    try:
        c = EffectConstruction[OutE, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[AvailabilityReport, OutE, R].refused(mem_err^, on_memory)
    var gathered = all_concurrent[ProbeResult, OutE, R, project](
        c, execution, width, probe_effects^
    )
    return gathered^.flat_map_once_with_storage[
        _ConcurrentReportCap,
        AvailabilityReport,
        _finish_concurrent_probes[OutE, R, on_memory],
    ](
        c,
        _ConcurrentReportCap(
            service^, role, traffic_ready, overall_ms, started_at
        ),
    )


def evaluate_live_probes_concurrent_effect[
    OutE: Movable & Deinitable,
    R: HasClock & HasMemory & HasMAXTaskProvider & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    on_memory: def(MemoryError) thin -> OutE,
](
    construction: EffectConstruction[OutE, R],
    execution: PreparedScopedExecution[OutE],
    width: PositiveWidth,
    var service: String,
    role: UInt8,
    deadlines: ProbeDeadlines,
    var probe_effects: PreparedValues[Effect[ProbeResult, OutE, R]],
    traffic_ready: Bool = True,
) raises WebError -> Effect[AvailabilityReport, OutE, R]:
    """Evaluate a bounded batch of live probe effects concurrently via `effect.runtime.traversal.all_concurrent`.
    """
    if deadlines.per_probe_ms <= 0 or deadlines.overall_ms <= 0:
        _ = probe_effects^
        raise WebError.availability(
            String("ProbeDeadlines per_probe_ms and overall_ms must be > 0")
        )
    var exec_clone: PreparedScopedExecution[OutE]
    var mem: PreparedMemory
    try:
        exec_clone = execution.try_clone()
        mem = construction.memory().try_clone()
    except mem_err:
        return Effect[AvailabilityReport, OutE, R].construction_refused(
            construction, mem_err^
        )
    var now_eff = clock_now[R, OutE, on_memory](mem)
    return now_eff^.flat_map_once_with_storage[
        _ConcurrentStartCap[OutE, R],
        AvailabilityReport,
        _run_concurrent_probes_after_clock[OutE, R, project, on_memory],
    ](
        construction,
        _ConcurrentStartCap[OutE, R](
            service^,
            role,
            traffic_ready,
            deadlines.overall_ms,
            exec_clone^,
            width,
            probe_effects^,
        ),
    )


# ---------------------------------------------------------------------------
# Registered Probe Table & PreparedAvailability (Sync + Live Effect Evaluation)
# ---------------------------------------------------------------------------


struct ProbeRegistration(Copyable, Movable, UnsafeAuditedCapture):
    """Registered operational probe entry with explicit last-known state or callable outcome.
    """

    var name: String
    var role: UInt8
    var required: Bool
    var available: Bool
    var simulated_elapsed_ms: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var name: String,
        role: UInt8,
        required: Bool,
        available: Bool = True,
        simulated_elapsed_ms: Int = 0,
    ) raises WebError:
        if not _is_valid_probe_name(StringSpan(name)):
            raise WebError.availability(String("invalid probe name"))
        if role > PROBE_ROLE_LIVENESS:
            raise WebError.availability(String("invalid probe role"))
        if simulated_elapsed_ms < 0:
            raise WebError.availability(
                String(
                    "ProbeRegistration simulated_elapsed_ms cannot be negative"
                )
            )
        self.name = name^
        self.role = role
        self.required = required
        self.available = available
        self.simulated_elapsed_ms = simulated_elapsed_ms

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.role = copy.role
        self.required = copy.required
        self.available = copy.available
        self.simulated_elapsed_ms = copy.simulated_elapsed_ms


struct _MergeLiveProbeCap(Movable, UnsafeAuditedCapture):
    var base: PreparedAvailability
    var role: UInt8
    var traffic_ready: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var base: PreparedAvailability,
        role: UInt8,
        traffic_ready: Bool,
    ):
        self.base = base^
        self.role = role
        self.traffic_ready = traffic_ready

    def into_parts(deinit self) -> Tuple[PreparedAvailability, UInt8, Bool]:
        return (self.base^, self.role, self.traffic_ready)


def _merge_live_probe_result(
    cap: _MergeLiveProbeCap, var live_result: ProbeResult
) -> AvailabilityReport:
    var signals = List[ProbeResult]()
    var elapsed_total = 0
    var replaced = False

    for i in range(len(cap.base.probes)):
        ref p = cap.base.probes[i]
        if p.role != cap.role and cap.role != PROBE_ROLE_HEALTH:
            continue
        if p.name == live_result.name and p.role == live_result.role:
            signals.append(live_result.copy())
            replaced = True
            continue
        var dur = p.simulated_elapsed_ms
        var state: UInt8
        if (
            dur > cap.base.deadlines.per_probe_ms
            or elapsed_total + dur > cap.base.deadlines.overall_ms
        ):
            state = SIGNAL_TIMED_OUT
            elapsed_total = cap.base.deadlines.overall_ms
        else:
            elapsed_total += dur
            state = SIGNAL_AVAILABLE if p.available else SIGNAL_UNAVAILABLE
        signals.append(ProbeResult(p.name.copy(), p.role, p.required, state))

    if not replaced:
        signals.append(live_result^)

    return _assemble_report_from_signals(
        cap.base.service.copy(), cap.role, cap.traffic_ready, signals^
    )


struct _SendAvailabilityCap(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var max_output_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, max_output_bytes: Int):
        self.max_output_bytes = max_output_bytes


def _send_availability_report[
    OutE: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> OutE,
    on_memory: def(MemoryError) thin -> OutE,
](
    var cap: _SendAvailabilityCap,
    var report: AvailabilityReport,
    mut env: R,
) -> Effect[NoneType, OutE, R]:
    var c: EffectConstruction[OutE, R]
    try:
        c = EffectConstruction[OutE, R](env.memory().try_clone(), on_memory)
    except mem_err:
        return Effect[NoneType, OutE, R].refused(mem_err^, on_memory)
    var status = UInt16(report.http_status())
    var body: AsgiBytes
    try:
        body = render_availability_asgi_bytes(
            report, env.asgi_payload_allocator(), cap.max_output_bytes
        )
    except web_err:
        if web_err.kind == WEB_ERR_MEMORY:
            var mcode = (
                web_err.memory_code if web_err.memory_code
                != 0 else MemoryError.BudgetExceeded
            )
            return Effect[NoneType, OutE, R].refused(
                MemoryError(mcode), on_memory
            )
        var mem: PreparedMemory
        try:
            mem = env.memory().try_clone()
        except mem_err:
            return Effect[NoneType, OutE, R].refused(mem_err^, on_memory)
        return Effect[NoneType, OutE, R].fail_once[on_memory](
            native_error(AsgiError.invalid()), mem
        )
    var hdrs = HeaderBuf[2]()
    _ = hdrs.push_static["content-type", "application/json; charset=utf-8"]()
    _ = hdrs.push_static["cache-control", "no-store"]()
    return asgi_send_http_complete[OutE, R, 2](
        c, native_error, status, hdrs, body^
    )


struct PreparedAvailability(Copyable, Movable, UnsafeAuditedCapture):
    """Operational availability evaluator supporting bounded deadlines, sync & live Effect probes,
    and all 6 canonical paths (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`).
    """

    var service: String
    var deadlines: ProbeDeadlines
    var max_output_bytes: Int
    var probes: List[ProbeRegistration]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var service: String,
        deadlines: ProbeDeadlines,
        max_output_bytes: Int,
    ) raises WebError:
        if not _is_valid_probe_name(StringSpan(service)):
            raise WebError.availability(String("invalid service identity"))
        if deadlines.per_probe_ms <= 0 or deadlines.overall_ms <= 0:
            raise WebError.availability(
                String("ProbeDeadlines per_probe_ms and overall_ms must be > 0")
            )
        if max_output_bytes <= 0:
            raise WebError.availability(
                String("PreparedAvailability max_output_bytes must be > 0")
            )
        self.service = service^
        self.deadlines = deadlines
        self.max_output_bytes = max_output_bytes
        self.probes = List[ProbeRegistration]()

    def __init__(out self, *, copy: Self):
        self.service = copy.service.copy()
        self.deadlines = copy.deadlines
        self.max_output_bytes = copy.max_output_bytes
        self.probes = copy.probes.copy()

    def register_probe(
        mut self,
        var name: String,
        role: UInt8,
        required: Bool,
        available: Bool = True,
        simulated_elapsed_ms: Int = 0,
    ) raises WebError:
        for i in range(len(self.probes)):
            if self.probes[i].name == name and self.probes[i].role == role:
                raise WebError.availability(String("duplicate probe identity"))
        self.probes.append(
            ProbeRegistration(
                name^, role, required, available, simulated_elapsed_ms
            )
        )

    def set_probe_status(
        mut self,
        name: StringSpan,
        role: UInt8,
        available: Bool,
        simulated_elapsed_ms: Int = 0,
    ) -> Bool:
        for i in range(len(self.probes)):
            if self.probes[i].name == name and self.probes[i].role == role:
                self.probes[i].available = available
                self.probes[i].simulated_elapsed_ms = simulated_elapsed_ms
                return True
        return False

    def evaluate(
        self, role: UInt8, traffic_ready: Bool = True
    ) -> AvailabilityReport:
        """Evaluate all probes for `role` honoring both per-probe and overall deadlines.

        Completed observations before overall expiry are preserved; probes exceeding either
        `per_probe_ms` or remaining `overall_ms` are classified as `SIGNAL_TIMED_OUT`.
        """
        var signals = List[ProbeResult]()
        var elapsed_total = 0

        for i in range(len(self.probes)):
            if self.probes[i].role != role and role != PROBE_ROLE_HEALTH:
                continue
            var dur = self.probes[i].simulated_elapsed_ms
            var state: UInt8
            if (
                dur > self.deadlines.per_probe_ms
                or elapsed_total + dur > self.deadlines.overall_ms
            ):
                state = SIGNAL_TIMED_OUT
                elapsed_total = self.deadlines.overall_ms
            else:
                elapsed_total += dur
                state = SIGNAL_AVAILABLE if self.probes[
                    i
                ].available else SIGNAL_UNAVAILABLE
            signals.append(
                ProbeResult(
                    self.probes[i].name.copy(),
                    self.probes[i].role,
                    self.probes[i].required,
                    state,
                )
            )

        return _assemble_report_from_signals(
            self.service.copy(), role, traffic_ready, signals^
        )

    def evaluate_with_maintenance(
        self, role: UInt8, maint: Maintenance
    ) -> AvailabilityReport:
        return self.evaluate(role, maint.traffic_ready())

    def evaluate_with_live_probe_effect[
        E: Movable & Deinitable,
        OutE: Movable & Deinitable,
        R: HasClock & HasMemory & Deinitable,
        on_memory: def(MemoryError) thin -> OutE,
    ](
        self,
        construction: EffectConstruction[OutE, R],
        role: UInt8,
        var live_probe: LiveProbe[E, R],
        traffic_ready: Bool = True,
    ) -> Effect[AvailabilityReport, OutE, R]:
        """Evaluate operational availability with a real non-blocking `LiveProbe[E, R]`.

        Runs `live_probe.sample` ONLY when `role == live_probe.role` or `role == PROBE_ROLE_HEALTH`,
        keeping `/live` shallow and free of database I/O while `/ready` and `/health` run live checks.
        """
        if role != live_probe.role and role != PROBE_ROLE_HEALTH:
            _ = live_probe^
            var mem: PreparedMemory
            try:
                mem = construction.memory().try_clone()
            except mem_err:
                return Effect[AvailabilityReport, OutE, R].construction_refused(
                    construction, mem_err^
                )
            return Effect[AvailabilityReport, OutE, R].succeed_once[on_memory](
                self.evaluate(role, traffic_ready), mem
            )
        var budget_ms = self.deadlines.per_probe_ms
        if self.deadlines.overall_ms < budget_ms:
            budget_ms = self.deadlines.overall_ms
        var probe_eff = _evaluate_probe_effect_checked[E, OutE, R, on_memory](
            construction, live_probe^, budget_ms
        )
        return probe_eff^.map_with_storage[
            _MergeLiveProbeCap, AvailabilityReport, _merge_live_probe_result
        ](
            construction,
            _MergeLiveProbeCap(self.copy(), role, traffic_ready),
        )

    def evaluate_with_live_probe_and_maintenance_effect[
        E: Movable & Deinitable,
        OutE: Movable & Deinitable,
        R: HasClock & HasMemory & Deinitable,
        on_memory: def(MemoryError) thin -> OutE,
    ](
        self,
        construction: EffectConstruction[OutE, R],
        role: UInt8,
        var live_probe: LiveProbe[E, R],
        maint: Maintenance,
    ) -> Effect[AvailabilityReport, OutE, R]:
        return self.evaluate_with_live_probe_effect[E, OutE, R, on_memory](
            construction, role, live_probe^, maint.traffic_ready()
        )

    def handle_operational_with_live_probe_effect[
        E: Movable & Deinitable,
        OutE: Movable & Deinitable,
        R: HasClock & HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
        native_error: def(AsgiError) thin -> OutE,
        on_memory: def(MemoryError) thin -> OutE,
    ](
        self,
        construction: EffectConstruction[OutE, R],
        scope: AsgiScope,
        var live_probe: LiveProbe[E, R],
        traffic_ready: Bool = True,
    ) -> Optional[Effect[NoneType, OutE, R]]:
        """Handle `/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez` asynchronously
        with a live non-blocking `LiveProbe[E, R]` (e.g. `sql_readiness_async_effect`).
        """
        var role_opt = match_operational_path(
            StringSpan(unsafe_from_utf8=scope.path_bytes())
        )
        guard case .some(role) = role_opt else:
            _ = live_probe^
            return None
        var report_eff = self.evaluate_with_live_probe_effect[
            E, OutE, R, on_memory
        ](construction, role, live_probe^, traffic_ready)
        return report_eff^.flat_map_once_with_storage[
            _SendAvailabilityCap,
            NoneType,
            _send_availability_report[OutE, R, native_error, on_memory],
        ](construction, _SendAvailabilityCap(self.max_output_bytes))

    def handle_operational_fast_sync[
        protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2
    ](
        self,
        scope: AsgiScope,
        mut reply: CAsgiQuickReply,
        payload_allocator: RegionAllocator,
        traffic_ready: Bool = True,
    ) raises WebError -> Optional[Int32]:
        """Handle `/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez` in Tier-1 `fast_sync`.
        """
        var role_opt = match_operational_path(
            StringSpan(unsafe_from_utf8=scope.path_bytes())
        )
        guard case .some(role) = role_opt else:
            return None
        var report = self.evaluate(role, traffic_ready)
        var body = render_availability_asgi_bytes(
            report, payload_allocator, self.max_output_bytes
        )
        if report.http_status() == 200:
            return AsgiQuickReply.write_bytes[
                200, "application/json; charset=utf-8", protocols
            ](reply, body^)
        return AsgiQuickReply.write_bytes[
            503, "application/json; charset=utf-8", protocols
        ](reply, body^)
