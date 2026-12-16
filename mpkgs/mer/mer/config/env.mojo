"""Zero-cost conditional-trait `MerEnv[Extensions, ...]` and `MerServices[Extensions, ...]`.

Backed by ONE `SharedSlot[MerServices[...]]` (single atomic refcount clone per request) with zero
thread-locals and zero bytes allocated for disabled extensions:
- Disabled extension fields collapse to `NoneType` (0 bytes in `MerServices`).
- Conditional Mojo 1.3 `where` trait conformances guarantee compile-time rejection if any view or
  handler demands a capability (`HasSqlClient`, `HasIdentity`, `HasOtel`, `HasTracingMemory`,
  `HasMAXTaskProvider`, etc.) whose extension was not enabled on `MerConfig`.
"""

from std.builtin.rebind import rebind_var
from effect import (
    HasCancellation,
    HasClock,
    HasLogger,
    HasMAXTaskProvider,
    HasMemory,
    HasMetricRecorder,
    HasTaskEnvironment,
    HasTracer,
    Logger,
    MAXCPUProvider,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
    RunCancellation,
    SharedSlot,
    Tracer,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiConnection,
    AsgiTokioRuntime,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    TokioSleepingClock,
)
from effect_html import HasHtmlMemory
from effect_tracing import HasTracingMemory, RustTracingBackend
from effect_otel import (
    HasOtel,
    HasOtelMemory,
    OtelBackend,
    OtelLoggingAdapter,
    OtelMetricRecorder,
    OtelTracingAdapter,
)
from effect_sql import (
    HasSqlClient,
    HasSqlMemory,
    HasSqlTokioRuntime,
    SharedTokioRuntime,
    SqlClient,
)
from effect_server_identity import (
    CAP_ALL,
    HasIdentity,
    HasIdentityMemory,
    IdentityHandle,
    POL_ALL,
)
from effect_server_web import (
    CatalogRuntime,
    OperationTracker,
    OutputCache,
    PreparedAvailability,
    PrometheusHost,
    ProtectedDashboard,
    RateLimiter,
    RuntimeSampler,
    WebRuntimeHandle,
)
from .extensions import (
    MER_CACHE_SEG_MASK,
    MER_EXT_AVAILABILITY,
    MER_EXT_DASHBOARD,
    MER_EXT_IDENTITY,
    MER_EXT_LOCALE,
    MER_EXT_MAX_TASKS,
    MER_EXT_NONE,
    MER_EXT_OTEL,
    MER_EXT_OUTPUT_CACHE,
    MER_EXT_PROMETHEUS,
    MER_EXT_RATE_LIMIT,
    MER_EXT_SQL,
    MER_EXT_TRACING,
    MER_EXT_WEB_SECURITY,
    validate_extension_dependencies,
)


# ---------------------------------------------------------------------------
# 1. Zero-Cost Origin-Preserving Reference Projection Helpers
# ---------------------------------------------------------------------------


@inline(.always)
def _rebind[T: AnyType, //, o: Origin](ref target: T) -> ref[o] T:
    return Pointer[T, o](unsafe_from_address=Int(Pointer(to=target)))[]


@inline(.always)
def _rebind_typed_ref[
    In: AnyType, //, Out: AnyType, o: Origin
](ref target: In) -> ref[o] Out:
    comptime assert (
        Out == In
    ), "conditional MerServices projection type mismatch"
    return Pointer[Out, o](unsafe_from_address=Int(Pointer(to=target)))[]


# ---------------------------------------------------------------------------
# 2. Shared Service Bag (`MerServices`) — 0 Bytes for Disabled Extensions
# ---------------------------------------------------------------------------


struct MerServices[
    Extensions: UInt32 = MER_EXT_NONE,
    IdCaps: UInt32 = CAP_ALL,
    IdPolicies: UInt32 = POL_ALL,
    TaskWidth: Int = 4,
    AppState: Movable & Deinitable = NoneType,
](Movable, UnsafeAuditedCapture):
    """Shared host-lifetime services pinned in ONE `SharedSlot` inside `MerControlSeg`.

    Every optional extension field resolves to `NoneType` (0 bytes) when its bit is clear in
    `Self.Extensions`, so minimal applications pay zero storage cost for unused packages.
    """

    comptime TracingAllocField: Movable & Deinitable = (
        RegionAllocator if (Self.Extensions & MER_EXT_TRACING) != 0 else NoneType
    )
    comptime TracingBackendField: Movable & Deinitable = (
        RustTracingBackend if (
            Self.Extensions & MER_EXT_TRACING
        ) != 0 else NoneType
    )
    comptime OtelAllocField: Movable & Deinitable = (
        RegionAllocator if (Self.Extensions & MER_EXT_OTEL) != 0 else NoneType
    )
    comptime OtelBackendField: Movable & Deinitable = (
        OtelBackend if (Self.Extensions & MER_EXT_OTEL) != 0 else NoneType
    )
    comptime TracerSvcField: Movable & Deinitable = (
        Tracer[OtelTracingAdapter] if (
            Self.Extensions & MER_EXT_OTEL
        ) != 0 else NoneType
    )
    comptime LoggerSvcField: Movable & Deinitable = (
        Logger[OtelLoggingAdapter] if (
            Self.Extensions & MER_EXT_OTEL
        ) != 0 else NoneType
    )
    comptime OtelRecorderField: Movable & Deinitable = (
        OtelMetricRecorder if (Self.Extensions & MER_EXT_OTEL) != 0 else NoneType
    )
    comptime SqlAllocField: Movable & Deinitable = (
        RegionAllocator if (Self.Extensions & MER_EXT_SQL) != 0 else NoneType
    )
    comptime SharedTokioField: Movable & Deinitable = (
        SharedTokioRuntime if (Self.Extensions & MER_EXT_SQL) != 0 else NoneType
    )
    comptime SqlClientField: Movable & Deinitable = (
        SqlClient if (Self.Extensions & MER_EXT_SQL) != 0 else NoneType
    )
    comptime IdentityAllocField: Movable & Deinitable = (
        RegionAllocator if (
            Self.Extensions & MER_EXT_IDENTITY
        ) != 0 else NoneType
    )
    comptime IdentityHandleField: Movable & Deinitable = (
        IdentityHandle[Self.IdCaps, Self.IdPolicies] if (
            Self.Extensions & MER_EXT_IDENTITY
        ) != 0 else NoneType
    )
    comptime WebRtField: Movable & Deinitable = (
        WebRuntimeHandle if (
            Self.Extensions & MER_EXT_WEB_SECURITY
        ) != 0 else NoneType
    )
    comptime PromHostField: Movable & Deinitable = (
        PrometheusHost if (
            Self.Extensions & MER_EXT_PROMETHEUS
        ) != 0 else NoneType
    )
    comptime CacheAllocField: Movable & Deinitable = (
        RegionAllocator if (
            Self.Extensions & MER_CACHE_SEG_MASK
        ) != 0 else NoneType
    )
    comptime OutputCacheField: Movable & Deinitable = (
        OutputCache if (
            Self.Extensions & MER_EXT_OUTPUT_CACHE
        ) != 0 else NoneType
    )
    comptime CatalogField: Movable & Deinitable = (
        CatalogRuntime if (Self.Extensions & MER_EXT_LOCALE) != 0 else NoneType
    )
    comptime AvailabilityField: Movable & Deinitable = (
        PreparedAvailability if (
            Self.Extensions & MER_EXT_AVAILABILITY
        ) != 0 else NoneType
    )
    comptime RateLimiterField: Movable & Deinitable = (
        RateLimiter if (
            Self.Extensions & MER_EXT_RATE_LIMIT
        ) != 0 else NoneType
    )
    comptime TrackerField: Movable & Deinitable = (
        OperationTracker if (
            Self.Extensions & MER_EXT_DASHBOARD
        ) != 0 else NoneType
    )
    comptime SamplerField: Movable & Deinitable = (
        RuntimeSampler if (
            Self.Extensions & MER_EXT_DASHBOARD
        ) != 0 else NoneType
    )
    comptime DashboardField: Movable & Deinitable = (
        ProtectedDashboard if (
            Self.Extensions & MER_EXT_DASHBOARD
        ) != 0 else NoneType
    )
    comptime TasksField: Movable & Deinitable = (
        MAXCPUProvider[Self.TaskWidth] if (
            Self.Extensions & MER_EXT_MAX_TASKS
        ) != 0 else NoneType
    )

    # Core unconditional fields (present for every Mer application)
    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var control_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var asgi_rt: AsgiTokioRuntime
    var clk: TokioSleepingClock

    # Conditional extension fields (0 bytes when disabled)
    var tracing_alloc: Self.TracingAllocField
    var tracing_backend: Self.TracingBackendField
    var otel_alloc: Self.OtelAllocField
    var otel_backend: Self.OtelBackendField
    var tracer_svc: Self.TracerSvcField
    var logger_svc: Self.LoggerSvcField
    var otel_recorder: Self.OtelRecorderField
    var sql_alloc: Self.SqlAllocField
    var shared_tokio: Self.SharedTokioField
    var sql_client: Self.SqlClientField
    var identity_alloc: Self.IdentityAllocField
    var identity_handle: Self.IdentityHandleField
    var web_rt: Self.WebRtField
    var prom_host: Self.PromHostField
    var cache_alloc: Self.CacheAllocField
    var output_cache: Self.OutputCacheField
    var catalog: Self.CatalogField
    var availability: Self.AvailabilityField
    var rate_limiter: Self.RateLimiterField
    var tracker: Self.TrackerField
    var sampler: Self.SamplerField
    var dashboard: Self.DashboardField
    var tasks: Self.TasksField
    var app_state: Self.AppState

    # Runtime render & RFC 9457 problem response bounds resolved from `MerResolvedPlan`
    var max_render_bytes: Int
    var max_problem_bytes: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.AppState]()

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var control_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var payload_alloc: RegionAllocator,
        var asgi_rt: AsgiTokioRuntime,
        var clk: TokioSleepingClock,
        var tracing_alloc: Self.TracingAllocField,
        var tracing_backend: Self.TracingBackendField,
        var otel_alloc: Self.OtelAllocField,
        var otel_backend: Self.OtelBackendField,
        var tracer_svc: Self.TracerSvcField,
        var logger_svc: Self.LoggerSvcField,
        var otel_recorder: Self.OtelRecorderField,
        var sql_alloc: Self.SqlAllocField,
        var shared_tokio: Self.SharedTokioField,
        var sql_client: Self.SqlClientField,
        var identity_alloc: Self.IdentityAllocField,
        var identity_handle: Self.IdentityHandleField,
        var web_rt: Self.WebRtField,
        var prom_host: Self.PromHostField,
        var cache_alloc: Self.CacheAllocField,
        var output_cache: Self.OutputCacheField,
        var catalog: Self.CatalogField,
        var availability: Self.AvailabilityField,
        var rate_limiter: Self.RateLimiterField,
        var tracker: Self.TrackerField,
        var sampler: Self.SamplerField,
        var dashboard: Self.DashboardField,
        var tasks: Self.TasksField,
        var app_state: Self.AppState,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ):
        validate_extension_dependencies[Self.Extensions]()
        require_owned_capture[Self.AppState]()
        comptime assert (
            Self.TaskWidth > 0
        ), "MerServices TaskWidth must be strictly positive"
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.control_mem = control_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.asgi_rt = asgi_rt^
        self.clk = clk^
        self.tracing_alloc = tracing_alloc^
        self.tracing_backend = tracing_backend^
        self.otel_alloc = otel_alloc^
        self.otel_backend = otel_backend^
        self.tracer_svc = tracer_svc^
        self.logger_svc = logger_svc^
        self.otel_recorder = otel_recorder^
        self.sql_alloc = sql_alloc^
        self.shared_tokio = shared_tokio^
        self.sql_client = sql_client^
        self.identity_alloc = identity_alloc^
        self.identity_handle = identity_handle^
        self.web_rt = web_rt^
        self.prom_host = prom_host^
        self.cache_alloc = cache_alloc^
        self.output_cache = output_cache^
        self.catalog = catalog^
        self.availability = availability^
        self.rate_limiter = rate_limiter^
        self.tracker = tracker^
        self.sampler = sampler^
        self.dashboard = dashboard^
        self.tasks = tasks^
        self.app_state = app_state^
        self.max_render_bytes = max_render_bytes
        self.max_problem_bytes = max_problem_bytes

    @staticmethod
    def core(
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var control_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var payload_alloc: RegionAllocator,
        var asgi_rt: AsgiTokioRuntime,
        var clk: TokioSleepingClock,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ) -> Self where (
        Self.Extensions == MER_EXT_NONE and Self.AppState == NoneType
    ):
        """Minimal zero-extension constructor for core HTTP/WS/HTML applications.
        """
        return Self(
            driver_mem^,
            cleanup_mem^,
            control_mem^,
            rust_alloc^,
            payload_alloc^,
            asgi_rt^,
            clk^,
            rebind_var[Self.TracingAllocField](NoneType()),
            rebind_var[Self.TracingBackendField](NoneType()),
            rebind_var[Self.OtelAllocField](NoneType()),
            rebind_var[Self.OtelBackendField](NoneType()),
            rebind_var[Self.TracerSvcField](NoneType()),
            rebind_var[Self.LoggerSvcField](NoneType()),
            rebind_var[Self.OtelRecorderField](NoneType()),
            rebind_var[Self.SqlAllocField](NoneType()),
            rebind_var[Self.SharedTokioField](NoneType()),
            rebind_var[Self.SqlClientField](NoneType()),
            rebind_var[Self.IdentityAllocField](NoneType()),
            rebind_var[Self.IdentityHandleField](NoneType()),
            rebind_var[Self.WebRtField](NoneType()),
            rebind_var[Self.PromHostField](NoneType()),
            rebind_var[Self.CacheAllocField](NoneType()),
            rebind_var[Self.OutputCacheField](NoneType()),
            rebind_var[Self.CatalogField](NoneType()),
            rebind_var[Self.AvailabilityField](NoneType()),
            rebind_var[Self.RateLimiterField](NoneType()),
            rebind_var[Self.TrackerField](NoneType()),
            rebind_var[Self.SamplerField](NoneType()),
            rebind_var[Self.DashboardField](NoneType()),
            rebind_var[Self.TasksField](NoneType()),
            rebind_var[Self.AppState](NoneType()),
            max_render_bytes,
            max_problem_bytes,
        )


# ---------------------------------------------------------------------------
# 3. Universal Conditional-Trait Per-Request Environment (`MerEnv`)
# ---------------------------------------------------------------------------


struct MerEnv[
    Extensions: UInt32 = MER_EXT_NONE,
    IdCaps: UInt32 = CAP_ALL,
    IdPolicies: UInt32 = POL_ALL,
    TaskWidth: Int = 4,
    AppState: Movable & Deinitable = NoneType,
](
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasCancellation,
    HasClock,
    HasHtmlMemory,
    HasIdentity where (Extensions & MER_EXT_IDENTITY) != 0,
    HasIdentityMemory where (Extensions & MER_EXT_IDENTITY) != 0,
    HasLogger where (Extensions & MER_EXT_OTEL) != 0,
    HasMAXTaskProvider where (Extensions & MER_EXT_MAX_TASKS) != 0,
    HasMemory,
    HasMetricRecorder where (Extensions & MER_EXT_OTEL) != 0,
    HasOtel where (Extensions & MER_EXT_OTEL) != 0,
    HasOtelMemory where (Extensions & MER_EXT_OTEL) != 0,
    HasSqlClient where (Extensions & MER_EXT_SQL) != 0,
    HasSqlMemory where (Extensions & MER_EXT_SQL) != 0,
    HasSqlTokioRuntime where (Extensions & MER_EXT_SQL) != 0,
    HasTaskEnvironment,
    HasTokioRuntime,
    HasTracer where (Extensions & MER_EXT_OTEL) != 0,
    HasTracingMemory where (Extensions & MER_EXT_TRACING) != 0,
    UnsafeAuditedCapture,
):
    """Per-request Effect environment backed by ONE `SharedSlot[MerServices[...]]`.

    Conforms unconditionally to core ASGI, Memory, Cancellation, Clock, Tokio, TaskEnvironment,
    and HTML memory traits, and conditionally (via Mojo 1.3 `where`) to optional capability traits
    strictly matching `Self.Extensions`.
    """

    comptime ServicesType = MerServices[
        Self.Extensions,
        Self.IdCaps,
        Self.IdPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]
    comptime SharedServices = SharedSlot[Self.ServicesType]
    comptime ClockType = TokioSleepingClock
    comptime TracerType = Tracer[OtelTracingAdapter]
    comptime LoggerType = Logger[OtelLoggingAdapter]
    comptime Recorder = OtelMetricRecorder
    comptime IdentityCaps: UInt32 = Self.IdCaps
    comptime IdentityPolicies: UInt32 = Self.IdPolicies
    comptime task_width: Int = Self.TaskWidth

    var services: Self.SharedServices
    var cancel: RunCancellation
    var conn: Optional[AsgiConnection]

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.AppState]()

    def __init__(
        out self,
        var services: Self.SharedServices,
        var cancel: RunCancellation,
        conn: Optional[AsgiConnection] = None,
    ):
        validate_extension_dependencies[Self.Extensions]()
        require_owned_capture[Self.AppState]()
        comptime assert (
            Self.TaskWidth > 0
        ), "MerEnv TaskWidth must be strictly positive"
        self.services = services^
        self.cancel = cancel^
        self.conn = conn

    @staticmethod
    def share_services(
        var services: Self.ServicesType,
        control_memory: PreparedMemory,
    ) raises MemoryError -> Self.SharedServices:
        """Pin `MerServices` inside ONE `SharedSlot` in consumer's `control_memory`.
        """
        var reserved = control_memory.reserve[Self.ServicesType]()
        var leased = reserved^.initialize(services^)
        return leased^.share()

    # -----------------------------------------------------------------------
    # Unconditional Core Accessors & Capability Traits
    # -----------------------------------------------------------------------

    def svc(ref self) -> ref[self] Self.ServicesType:
        return _rebind[origin_of(self)](self.services.value())

    def control_memory(ref self) -> ref[self] PreparedMemory:
        return _rebind[origin_of(self)](self.services.value().control_mem)

    def memory(ref self) -> ref[self] PreparedMemory:
        return _rebind[origin_of(self)](self.services.value().driver_mem)

    def asgi_driver_memory(ref self) -> ref[self] PreparedMemory:
        return _rebind[origin_of(self)](self.services.value().driver_mem)

    def asgi_cleanup_memory(ref self) -> ref[self] PreparedMemory:
        return _rebind[origin_of(self)](self.services.value().cleanup_mem)

    def rust_server_allocator(ref self) -> ref[self] RegionAllocator:
        return _rebind[origin_of(self)](self.services.value().rust_alloc)

    def asgi_payload_allocator(ref self) -> ref[self] RegionAllocator:
        return _rebind[origin_of(self)](self.services.value().payload_alloc)

    def html_allocator(ref self) -> ref[self] RegionAllocator:
        return _rebind[origin_of(self)](self.services.value().payload_alloc)

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        return _rebind[origin_of(self)](self.services.value().asgi_rt)

    def clock(ref self) -> ref[self] TokioSleepingClock:
        return _rebind[origin_of(self)](self.services.value().clk)

    def cancellation(ref self) -> ref[self] RunCancellation:
        return self.cancel

    def asgi_connection(self) -> Optional[AsgiConnection]:
        return self.conn

    def task_environment(self) raises MemoryError -> Self:
        return Self(
            self.services.try_clone(), self.cancel.try_clone(), self.conn
        )

    def snapshot_host_services(self) raises MemoryError -> Self.SharedServices:
        return self.services.try_clone()

    @staticmethod
    def bind_request(
        services: Self.SharedServices,
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        return Self(services.try_clone(), cancel^, connection)

    # -----------------------------------------------------------------------
    # Conditional Tracing Capability (`MER_EXT_TRACING`)
    # -----------------------------------------------------------------------

    def tracing_segment_allocator(
        ref self,
    ) -> ref[self] RegionAllocator where (
        Self.Extensions & MER_EXT_TRACING
    ) != 0:
        return _rebind_typed_ref[RegionAllocator, origin_of(self)](
            self.services.value().tracing_alloc
        )

    def tracing_control_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (
        Self.Extensions & MER_EXT_TRACING
    ) != 0:
        return _rebind_typed_ref[PreparedMemory, origin_of(self)](
            self.services.value().control_mem
        )

    def tracing_backend(
        ref self,
    ) -> ref[self] RustTracingBackend where (
        Self.Extensions & MER_EXT_TRACING
    ) != 0:
        return _rebind_typed_ref[RustTracingBackend, origin_of(self)](
            self.services.value().tracing_backend
        )

    # -----------------------------------------------------------------------
    # Conditional OpenTelemetry Capabilities (`MER_EXT_OTEL`)
    # -----------------------------------------------------------------------

    def otel_segment_allocator(
        ref self,
    ) -> ref[self] RegionAllocator where (Self.Extensions & MER_EXT_OTEL) != 0:
        return _rebind_typed_ref[RegionAllocator, origin_of(self)](
            self.services.value().otel_alloc
        )

    def otel_control_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (Self.Extensions & MER_EXT_OTEL) != 0:
        return _rebind_typed_ref[PreparedMemory, origin_of(self)](
            self.services.value().control_mem
        )

    def otel(
        ref self,
    ) -> ref[self] OtelBackend where (Self.Extensions & MER_EXT_OTEL) != 0:
        return _rebind_typed_ref[OtelBackend, origin_of(self)](
            self.services.value().otel_backend
        )

    def tracer(
        ref self,
    ) -> ref[self] Tracer[OtelTracingAdapter] where (
        Self.Extensions & MER_EXT_OTEL
    ) != 0:
        return _rebind_typed_ref[Tracer[OtelTracingAdapter], origin_of(self)](
            self.services.value().tracer_svc
        )

    def logger(
        ref self,
    ) -> ref[self] Logger[OtelLoggingAdapter] where (
        Self.Extensions & MER_EXT_OTEL
    ) != 0:
        return _rebind_typed_ref[Logger[OtelLoggingAdapter], origin_of(self)](
            self.services.value().logger_svc
        )

    def metric_recorder(
        ref self,
    ) -> ref[self] OtelMetricRecorder where (
        Self.Extensions & MER_EXT_OTEL
    ) != 0:
        return _rebind_typed_ref[OtelMetricRecorder, origin_of(self)](
            self.services.value().otel_recorder
        )

    # -----------------------------------------------------------------------
    # Conditional SQL Capabilities (`MER_EXT_SQL`)
    # -----------------------------------------------------------------------

    def sql_segment_allocator(
        ref self,
    ) -> ref[self] RegionAllocator where (Self.Extensions & MER_EXT_SQL) != 0:
        return _rebind_typed_ref[RegionAllocator, origin_of(self)](
            self.services.value().sql_alloc
        )

    def sql_control_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (Self.Extensions & MER_EXT_SQL) != 0:
        return _rebind_typed_ref[PreparedMemory, origin_of(self)](
            self.services.value().control_mem
        )

    def sql_client(
        ref self,
    ) -> ref[self] SqlClient where (Self.Extensions & MER_EXT_SQL) != 0:
        return _rebind_typed_ref[SqlClient, origin_of(self)](
            self.services.value().sql_client
        )

    def sql_tokio_runtime(
        ref self,
    ) -> ref[self] SharedTokioRuntime where (
        Self.Extensions & MER_EXT_SQL
    ) != 0:
        return _rebind_typed_ref[SharedTokioRuntime, origin_of(self)](
            self.services.value().shared_tokio
        )

    # -----------------------------------------------------------------------
    # Conditional Identity Capabilities (`MER_EXT_IDENTITY`)
    # -----------------------------------------------------------------------

    def identity_segment_allocator(
        ref self,
    ) -> ref[self] RegionAllocator where (
        Self.Extensions & MER_EXT_IDENTITY
    ) != 0:
        return _rebind_typed_ref[RegionAllocator, origin_of(self)](
            self.services.value().identity_alloc
        )

    def identity_control_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (
        Self.Extensions & MER_EXT_IDENTITY
    ) != 0:
        return _rebind_typed_ref[PreparedMemory, origin_of(self)](
            self.services.value().control_mem
        )

    def identity(
        ref self,
    ) -> ref[self] IdentityHandle[
        Self.IdentityCaps, Self.IdentityPolicies
    ] where (Self.Extensions & MER_EXT_IDENTITY) != 0:
        return _rebind_typed_ref[
            IdentityHandle[Self.IdentityCaps, Self.IdentityPolicies],
            origin_of(self),
        ](self.services.value().identity_handle)

    # -----------------------------------------------------------------------
    # Conditional MAX Task Provider (`MER_EXT_MAX_TASKS`)
    # -----------------------------------------------------------------------

    def task_provider(
        ref self,
    ) -> ref[self] MAXCPUProvider[Self.task_width] where (
        Self.Extensions & MER_EXT_MAX_TASKS
    ) != 0:
        return _rebind_typed_ref[
            MAXCPUProvider[Self.task_width], origin_of(self)
        ](self.services.value().tasks)

    # -----------------------------------------------------------------------
    # Conditional Web, Cache, Localization, Availability & Operability Accessors
    # -----------------------------------------------------------------------

    def web_rt(
        ref self,
    ) -> ref[self] WebRuntimeHandle where (
        Self.Extensions & MER_EXT_WEB_SECURITY
    ) != 0:
        return _rebind_typed_ref[WebRuntimeHandle, origin_of(self)](
            self.services.value().web_rt
        )

    def prom_host(
        ref self,
    ) -> ref[self] PrometheusHost where (
        Self.Extensions & MER_EXT_PROMETHEUS
    ) != 0:
        return _rebind_typed_ref[PrometheusHost, origin_of(self)](
            self.services.value().prom_host
        )

    def cache_allocator(
        ref self,
    ) -> ref[self] RegionAllocator where (
        Self.Extensions & MER_CACHE_SEG_MASK
    ) != 0:
        return _rebind_typed_ref[RegionAllocator, origin_of(self)](
            self.services.value().cache_alloc
        )

    def output_cache(
        ref self,
    ) -> ref[self] OutputCache where (
        Self.Extensions & MER_EXT_OUTPUT_CACHE
    ) != 0:
        return _rebind_typed_ref[OutputCache, origin_of(self)](
            self.services.value().output_cache
        )

    def catalog(
        ref self,
    ) -> ref[self] CatalogRuntime where (Self.Extensions & MER_EXT_LOCALE) != 0:
        return _rebind_typed_ref[CatalogRuntime, origin_of(self)](
            self.services.value().catalog
        )

    def availability(
        ref self,
    ) -> ref[self] PreparedAvailability where (
        Self.Extensions & MER_EXT_AVAILABILITY
    ) != 0:
        return _rebind_typed_ref[PreparedAvailability, origin_of(self)](
            self.services.value().availability
        )

    def rate_limiter(
        ref self,
    ) -> ref[self] RateLimiter where (
        Self.Extensions & MER_EXT_RATE_LIMIT
    ) != 0:
        return _rebind_typed_ref[RateLimiter, origin_of(self)](
            self.services.value().rate_limiter
        )

    def tracker(
        ref self,
    ) -> ref[self] OperationTracker where (
        Self.Extensions & MER_EXT_DASHBOARD
    ) != 0:
        return _rebind_typed_ref[OperationTracker, origin_of(self)](
            self.services.value().tracker
        )

    def sampler(
        ref self,
    ) -> ref[self] RuntimeSampler where (
        Self.Extensions & MER_EXT_DASHBOARD
    ) != 0:
        return _rebind_typed_ref[RuntimeSampler, origin_of(self)](
            self.services.value().sampler
        )

    def dashboard(
        ref self,
    ) -> ref[self] ProtectedDashboard where (
        Self.Extensions & MER_EXT_DASHBOARD
    ) != 0:
        return _rebind_typed_ref[ProtectedDashboard, origin_of(self)](
            self.services.value().dashboard
        )

    # -----------------------------------------------------------------------
    # Conditional Application State Accessor (`with_app_state[T]()`)
    # -----------------------------------------------------------------------

    def app_state(
        ref self,
    ) -> ref[self] Self.AppState where Self.AppState != NoneType:
        return _rebind[origin_of(self)](self.services.value().app_state)
