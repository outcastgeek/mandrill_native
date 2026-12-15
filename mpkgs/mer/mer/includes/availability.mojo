"""Opt-in `mer.includes.availability` module over `mpkgs/effect_server_web.availability`.

Provides:
- `mer_availability()` / `MerAvailabilityInclude`: compile-time `MerConfig` include enabling
  `MER_EXT_AVAILABILITY` (unlocking `MerCacheSeg` and `PreparedAvailability` in `MerEnv`).
- `mer_availability_routes()` / `MerAvailabilityRoutesInclude`: compile-time `MerConfig` include
  enabling `MER_EXT_AVAILABILITY` AND declaring the 6 canonical operational routes
  (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`) with `GET | HEAD` and `fast_sync=True`.
- `prepare_mer_availability`, `prepare_mer_availability_with_probes`, `mer_sql_readiness_live_probe`,
  `handle_mer_availability_request`, `handle_mer_availability_with_maintenance`,
  `handle_mer_availability_fast_sync`, and `handle_mer_availability_live_probe_effect`.
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    HasClock,
    HasMemory,
    MemoryError,
    RegionAllocator,
)
from asgi import (
    ASGI_METHOD_GET,
    ASGI_METHOD_HEAD,
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiError,
    AsgiScope,
    CAsgiQuickReply,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
)
from effect_sql import SqlClient
from effect_server_web import (
    LiveProbe,
    Maintenance,
    PROBE_ROLE_READINESS,
    PreparedAvailability,
    ProbeDeadlines,
    ProbeRegistration,
    WebError,
    match_operational_path,
    render_availability_asgi_bytes,
    sql_readiness_async_effect,
)
from ..config import (
    ACT_FLAG_FAST_SYNC,
    ActionAppend,
    ActionEmpty,
    MER_EXT_AVAILABILITY,
    MerConfig,
    NoTarget,
    RouteAction,
)
from ..http import MerRequest, MerResponse


# ---------------------------------------------------------------------------
# 1. Compile-Time `MerConfig` Includes
# ---------------------------------------------------------------------------

comptime MER_AVAILABILITY_METHOD_MASK: UInt32 = (
    ASGI_METHOD_GET | ASGI_METHOD_HEAD
)

comptime MerAvailabilityInclude = MerConfig[ActionEmpty, MER_EXT_AVAILABILITY]

comptime MerAvailabilityRoutesActions = ActionAppend[
    ActionAppend[
        ActionAppend[
            ActionAppend[
                ActionAppend[
                    ActionAppend[
                        ActionEmpty,
                        RouteAction[
                            StaticString("mer_health"),
                            StaticString("/health"),
                            MER_AVAILABILITY_METHOD_MASK,
                            NoTarget,
                            StaticString(""),
                            ACT_FLAG_FAST_SYNC,
                            NoTarget,
                        ],
                    ],
                    RouteAction[
                        StaticString("mer_healthz"),
                        StaticString("/healthz"),
                        MER_AVAILABILITY_METHOD_MASK,
                        NoTarget,
                        StaticString(""),
                        ACT_FLAG_FAST_SYNC,
                        NoTarget,
                    ],
                ],
                RouteAction[
                    StaticString("mer_ready"),
                    StaticString("/ready"),
                    MER_AVAILABILITY_METHOD_MASK,
                    NoTarget,
                    StaticString(""),
                    ACT_FLAG_FAST_SYNC,
                    NoTarget,
                ],
            ],
            RouteAction[
                StaticString("mer_readyz"),
                StaticString("/readyz"),
                MER_AVAILABILITY_METHOD_MASK,
                NoTarget,
                StaticString(""),
                ACT_FLAG_FAST_SYNC,
                NoTarget,
            ],
        ],
        RouteAction[
            StaticString("mer_live"),
            StaticString("/live"),
            MER_AVAILABILITY_METHOD_MASK,
            NoTarget,
            StaticString(""),
            ACT_FLAG_FAST_SYNC,
            NoTarget,
        ],
    ],
    RouteAction[
        StaticString("mer_livez"),
        StaticString("/livez"),
        MER_AVAILABILITY_METHOD_MASK,
        NoTarget,
        StaticString(""),
        ACT_FLAG_FAST_SYNC,
        NoTarget,
    ],
]

comptime MerAvailabilityRoutesInclude = MerConfig[
    MerAvailabilityRoutesActions, MER_EXT_AVAILABILITY
]


def mer_availability() -> MerAvailabilityInclude:
    """Return the opt-in `MerConfig` include enabling `MER_EXT_AVAILABILITY`."""
    return MerAvailabilityInclude()


def mer_availability_routes() -> MerAvailabilityRoutesInclude:
    """Return the opt-in `MerConfig` include enabling `MER_EXT_AVAILABILITY` and declaring
    all 6 canonical operational routes (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`).
    """
    return (
        MerConfig[ActionEmpty, MER_EXT_AVAILABILITY]()
        .add_route[
            StaticString("mer_health"),
            StaticString("/health"),
            MER_AVAILABILITY_METHOD_MASK,
            fast_sync=True,
        ]()
        .add_route[
            StaticString("mer_healthz"),
            StaticString("/healthz"),
            MER_AVAILABILITY_METHOD_MASK,
            fast_sync=True,
        ]()
        .add_route[
            StaticString("mer_ready"),
            StaticString("/ready"),
            MER_AVAILABILITY_METHOD_MASK,
            fast_sync=True,
        ]()
        .add_route[
            StaticString("mer_readyz"),
            StaticString("/readyz"),
            MER_AVAILABILITY_METHOD_MASK,
            fast_sync=True,
        ]()
        .add_route[
            StaticString("mer_live"),
            StaticString("/live"),
            MER_AVAILABILITY_METHOD_MASK,
            fast_sync=True,
        ]()
        .add_route[
            StaticString("mer_livez"),
            StaticString("/livez"),
            MER_AVAILABILITY_METHOD_MASK,
            fast_sync=True,
        ]()
    )


# ---------------------------------------------------------------------------
# 2. Runtime Prepare, Live Probe & Request Handler Helpers
# ---------------------------------------------------------------------------


def prepare_mer_availability(
    var service: String,
    per_probe_ms: Int,
    overall_ms: Int,
    max_output_bytes: Int,
) raises WebError -> PreparedAvailability:
    """Prepare a bounded `PreparedAvailability` evaluator with explicit deadlines and output cap.
    """
    var deadlines = ProbeDeadlines.create(per_probe_ms, overall_ms)
    return PreparedAvailability(service^, deadlines, max_output_bytes)


def prepare_mer_availability_with_probes(
    var service: String,
    per_probe_ms: Int,
    overall_ms: Int,
    max_output_bytes: Int,
    probes: List[ProbeRegistration],
) raises WebError -> PreparedAvailability:
    """Prepare `PreparedAvailability` and register all consumer-supplied `ProbeRegistration`s.
    """
    var avail = prepare_mer_availability(
        service^, per_probe_ms, overall_ms, max_output_bytes
    )
    for i in range(len(probes)):
        avail.register_probe(
            probes[i].name.copy(),
            probes[i].role,
            probes[i].required,
            probes[i].available,
            probes[i].simulated_elapsed_ms,
        )
    return avail^


def mer_sql_readiness_live_probe[
    R: HasMemory & Deinitable
](
    var name: String,
    required: Bool,
    construction: EffectConstruction[WebError, R],
    sql_client: SqlClient,
) raises WebError -> LiveProbe[WebError, R]:
    """Build a non-blocking live SQL readiness `LiveProbe` executing `SELECT 1` per request.
    """
    var sample = sql_readiness_async_effect[R](construction, sql_client)
    return LiveProbe[WebError, R](
        name^, PROBE_ROLE_READINESS, required, sample^
    )


def handle_mer_availability_request[
    R: HasMemory & Deinitable
](
    avail: PreparedAvailability,
    req: MerRequest[R],
    traffic_ready: Bool = True,
) raises WebError -> Optional[MerResponse]:
    """Handle `/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez` for a `MerRequest[R]`.

    Delegates path matching to `effect_server_web.match_operational_path`, evaluation to
    `PreparedAvailability.evaluate`, and redacted JSON rendering into `req.payload_allocator()`
    to `effect_server_web.render_availability_asgi_bytes`.
    Returns `None` when `req.path()` is not an operational availability path.
    """
    var path_str = req.path()
    var role_opt = match_operational_path(StringSpan(path_str))
    guard case .some(role) = role_opt else:
        return None
    var report = avail.evaluate(role, traffic_ready)
    var body = render_availability_asgi_bytes(
        report, req.payload_allocator(), avail.max_output_bytes
    )
    var resp = MerResponse.json_bytes(
        body^, status_code=UInt16(report.http_status())
    ).with_cache_control(String("no-store"))
    return Optional(resp^)


def handle_mer_availability_with_maintenance[
    R: HasMemory & Deinitable
](
    avail: PreparedAvailability,
    maint: Maintenance,
    req: MerRequest[R],
) raises WebError -> Optional[MerResponse]:
    """Handle operational availability requests reflecting live `Maintenance.traffic_ready()`.
    """
    return handle_mer_availability_request(
        avail, req, traffic_ready=maint.traffic_ready()
    )


def handle_mer_availability_fast_sync[
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2
](
    avail: PreparedAvailability,
    scope: AsgiScope,
    mut reply: CAsgiQuickReply,
    payload_alloc: RegionAllocator,
    traffic_ready: Bool = True,
) raises WebError -> Optional[Int32]:
    """Tier-1 zero-spinlock `fast_sync` operational handler delegating to `PreparedAvailability`.
    """
    return avail.handle_operational_fast_sync[protocols](
        scope, reply, payload_alloc, traffic_ready
    )


def handle_mer_availability_live_probe_effect[
    E: Movable & Deinitable,
    OutE: Movable & Deinitable,
    R: HasClock & HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    native_error: def(AsgiError) thin -> OutE,
    on_memory: def(MemoryError) thin -> OutE,
](
    avail: PreparedAvailability,
    construction: EffectConstruction[OutE, R],
    scope: AsgiScope,
    var live_probe: LiveProbe[E, R],
    traffic_ready: Bool = True,
) -> Optional[Effect[NoneType, OutE, R]]:
    """Handle operational paths asynchronously with a live non-blocking `LiveProbe[E, R]`.
    """
    return avail.handle_operational_with_live_probe_effect[
        E, OutE, R, native_error, on_memory
    ](construction, scope, live_probe^, traffic_ready)
