"""Live `WatchReceiver` Datastar SSE telemetry stream view (`GET /dashboard/stream`)."""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiScope, HttpResponseHandle
from effect_server_web import (
    AvailabilityReport,
    LiveProbe,
    PROBE_ROLE_READINESS,
    WebError,
    query_param_value,
    sql_readiness_async_effect,
    stream_dashboard_live_sse,
)
from mer import MerError, MerRequest, MerResponse
from ..env import CafeEnv
from .errors import (
    CafeError,
    drop_http_done_committed,
    mer_http_err,
    on_mer_asgi_err,
    on_mer_cafe_mem,
    on_web_mem,
)
from .http import run_with_env


@fieldwise_init
struct _DashStreamCap(Movable, UnsafeAuditedCapture):
    var max_events: Int

    @staticmethod
    def audit_capture():
        pass


def build_live_sql_avail_effect(
    c: EffectConstruction[MerError[CafeError], CafeEnv], mut env: CafeEnv
) -> Effect[AvailabilityReport, MerError[CafeError], CafeEnv]:
    """Evaluate non-blocking live SQL readiness probe (`orders-database`) against `SqlClient`.
    """
    var web_c: EffectConstruction[WebError, CafeEnv]
    try:
        web_c = EffectConstruction[WebError, CafeEnv](
            env.memory().try_clone(), on_web_mem
        )
        var probe_eff = sql_readiness_async_effect[CafeEnv](
            web_c, env.sql_client()
        )
        var live_probe = LiveProbe[WebError, CafeEnv](
            String("orders-database"),
            PROBE_ROLE_READINESS,
            True,
            probe_eff^,
        )
        return (
            env.availability().evaluate_with_live_probe_and_maintenance_effect[
                WebError, MerError[CafeError], CafeEnv, on_mer_cafe_mem
            ](
                c,
                PROBE_ROLE_READINESS,
                live_probe^,
                env.app_state().maintenance,
            )
        )
    except err:
        _ = err
        return Effect[
            AvailabilityReport, MerError[CafeError], CafeEnv
        ].fail_once[on_mer_cafe_mem](
            mer_http_err(UInt16(503), "availability_probe_failed"),
            env.memory(),
        )


def _parse_max_events(scope: AsgiScope) -> Int:
    """Parse `?max_events=N` (default 1 for non-streaming HTTP clients; 0 for continuous browser SSE).
    """
    var raw = query_param_value(
        StringSpan(unsafe_from_utf8=scope.query_bytes()), "max_events"
    )
    if len(raw.as_bytes()) == 0:
        return 1
    try:
        var v = Int(raw)
        return v if v >= 0 else 1
    except parse_err:
        _ = parse_err
        return 1


def _start_live_dashboard_sse(
    var cap: _DashStreamCap, var avail: AvailabilityReport, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
            on_mer_cafe_mem
        ](MerResponse.empty(UInt16(200)), c.memory())
    try:
        _ = env.sampler().sample_now()
        var handle = HttpResponseHandle.begin(conn)
        return stream_dashboard_live_sse[
            MerError[CafeError], CafeEnv, on_mer_asgi_err, on_mer_cafe_mem
        ](
            env.dashboard(),
            True,
            env.sampler(),
            avail,
            handle^,
            c,
            max_events=cap.max_events,
            event_prefix=StringSpan("cafe-telemetry"),
        ).map_with_storage[
            Int, MerResponse, drop_http_done_committed
        ](
            c, 0
        )
    except web_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(web_err)), c.memory())


def _start_dashboard_stream(
    var cap: _DashStreamCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return build_live_sql_avail_effect(c, env).flat_map_once_with_storage[
        _DashStreamCap, MerResponse, _start_live_dashboard_sse
    ](c, cap^)


def dashboard_stream_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /dashboard/stream`."""
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(401), "unauthorized")
        )
    var grant_opt = req.identity_grant()
    if not grant_opt:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(401), "unauthorized")
        )
    var sg = grant_opt.take()
    var is_op = sg.authenticated and (
        sg.has_role("operator") or sg.has_role("OPERATOR")
    )
    if not is_op:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(403), "operator_required")
        )
    return run_with_env[_DashStreamCap, _start_dashboard_stream](
        req, _DashStreamCap(_parse_max_events(scope))
    )
