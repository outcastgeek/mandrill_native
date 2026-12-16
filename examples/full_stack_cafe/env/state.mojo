"""Application-specific `CafeState` embedded inside `MerEnv[..., AppState=CafeState]`."""

from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import CAP_ALL, POL_ALL
from effect_server_web import (
    DependentReadThrough,
    MAINT_OPEN,
    Maintenance,
    ReadThrough,
    Retain,
    RetryAfter,
    SessionAdmission,
)
from mer import MB, MerAppInitContext, MerEnv, MerError
from ..budget import CAFE_MER_EXTENSIONS
from .stats import CafeStats


struct CafeState(Movable, UnsafeAuditedCapture):
    """The 6 Cafe-specific regional services embedded inside `MerServices.app_state`.

    All 23 framework/extension services (SQL, Identity, OTel, Tracing, Web, Prometheus,
    OutputCache, CatalogRuntime, Availability, RateLimiter, Tracker, Sampler, Dashboard,
    MAXCPUProvider) live natively on `MerServices`.
    """

    var maintenance: Maintenance
    var ws_admission: SessionAdmission
    var stream_admission: SessionAdmission
    var read_through: ReadThrough
    var dep_cache: DependentReadThrough
    var stats: CafeStats

    @staticmethod
    def audit_capture():
        Maintenance.audit_capture()
        SessionAdmission.audit_capture()
        ReadThrough.audit_capture()
        DependentReadThrough.audit_capture()
        CafeStats.audit_capture()

    def __init__(
        out self,
        var maintenance: Maintenance,
        var ws_admission: SessionAdmission,
        var stream_admission: SessionAdmission,
        var read_through: ReadThrough,
        var dep_cache: DependentReadThrough,
        var stats: CafeStats,
    ):
        self.maintenance = maintenance^
        self.ws_admission = ws_admission^
        self.stream_admission = stream_admission^
        self.read_through = read_through^
        self.dep_cache = dep_cache^
        self.stats = stats^


comptime CafeEnv = MerEnv[CAFE_MER_EXTENSIONS, CAP_ALL, POL_ALL, 4, CafeState]
comptime CafeServices = CafeEnv.ServicesType


def init_cafe_state[
    E: Movable & Deinitable
](ctx: MerAppInitContext[CAFE_MER_EXTENSIONS]) raises MerError[E] -> CafeState:
    """Initialize all 6 Cafe-specific regional services strictly inside `MerControlSeg` and `MerCacheSeg`.
    """
    var maintenance: Maintenance
    var ws_admission: SessionAdmission
    var stream_admission: SessionAdmission
    var read_through: ReadThrough
    var dep_cache: DependentReadThrough
    try:
        maintenance = Maintenance.create(
            ctx.control_memory(),
            MAINT_OPEN,
            RetryAfter.from_seconds(UInt64(30)),
        )
        ws_admission = SessionAdmission.create(
            ctx.control_memory(), maximum=16, listeners=4
        )
        stream_admission = SessionAdmission.create(
            ctx.control_memory(), maximum=16, listeners=4
        )
        read_through = ReadThrough.create(
            ctx.control_memory(),
            ctx.cache_allocator(),
            Retain.bounded(16, Int64(30_000)),
            8192,
            max_active_loads=64,
            drain_listeners=2,
        )
        dep_cache = DependentReadThrough.create(
            ctx.control_memory(),
            ctx.cache_allocator(),
            Retain.bounded(16, Int64(30_000)),
            8192,
            4,
            max_active_loads=64,
            drain_listeners=2,
        )
    except web_err:
        raise MerError[E].from_web(web_err)

    var stats: CafeStats
    try:
        stats = CafeStats.create(
            ctx.control_memory(),
            ctx.root_memory_bytes // MB,
            0,
            0,
            ctx.otel_console,
        )
    except mem_err:
        raise MerError[E].from_memory(mem_err)

    return CafeState(
        maintenance^,
        ws_admission^,
        stream_admission^,
        read_through^,
        dep_cache^,
        stats^,
    )
