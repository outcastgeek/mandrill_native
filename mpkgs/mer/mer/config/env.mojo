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
    Effect,
    EffectConstruction,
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
    SlotLease,
    Tracer,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiConnection,
    AsgiRouteTable,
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
from .db_session import MerDbSession
from .request_state import (
    MerRequestState,
    MerStateFinishedCallback,
    MerStateFinishedCallbackWithServices,
    MerStatePureFinishedCallback,
    MerStatePureResponseCallback,
    MerStateResponseCallback,
    MerStateResponseCallbackWithServices,
)
from ..http.errors import MerError
from ..http.request import MerRequest
from ..http.response import MerResponse, _mer_on_memory


# ---------------------------------------------------------------------------
# 0. Structural Per-Request Environment Trait (`HasMerRequest`)
# ---------------------------------------------------------------------------


trait HasMerRequest(HasMemory):
    """Capability trait implemented by every `MerEnv` carrying live per-request Pyramid state."""

    comptime ServicesType: Movable & Deinitable

    def has_request_state(self) -> Bool:
        ...

    def mer_request(ref self) -> ref[self] MerRequest:
        ...

    def mer_request_state(
        ref self,
    ) -> ref[self] MerRequestState:
        ...

    def services_ref(ref self) -> ref[self] Self.ServicesType:
        ...

    def control_memory(ref self) -> ref[self] PreparedMemory:
        ...

    def asgi_cleanup_memory(ref self) -> ref[self] PreparedMemory:
        ...

    def asgi_payload_allocator(ref self) -> ref[self] RegionAllocator:
        ...

    def max_render_bytes(self) -> Int:
        ...

    def max_problem_bytes(self) -> Int:
        ...

    def attach_request(
        mut self, var request: MerRequest, subrequest_depth: Int = 0
    ) raises MemoryError -> Optional[
        SlotLease[MerRequestState]
    ]:
        ...

    def attach_request_state(
        mut self,
        var lease: Optional[SlotLease[MerRequestState]],
    ) -> Optional[SlotLease[MerRequestState]]:
        ...

    def detach_request_state(
        mut self,
    ) -> Optional[SlotLease[MerRequestState]]:
        ...

    def push_subrequest(
        mut self, var request: MerRequest
    ) raises MemoryError:
        ...

    def pop_subrequest(mut self):
        ...

    def finish_active_request(mut self):
        ...

    def add_response_callback(mut self, cb: MerStateResponseCallback):
        ...

    def add_finished_callback(mut self, cb: MerStateFinishedCallback):
        ...

    def drain_response_callbacks(mut self, mut resp: MerResponse):
        ...


def env_effect_construction[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](env: R) raises MemoryError -> EffectConstruction[MerError[E], R]:
    """Build an `EffectConstruction[MerError[E], R]` from any `HasMemory` environment."""
    return EffectConstruction[MerError[E], R](
        env.memory().try_clone(), _mer_on_memory[E]
    )


def env_succeed[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](env: R, var value: A) -> Effect[A, MerError[E], R]:
    """Lift `value` into a succeeding `Effect[A, MerError[E], R]` using `env.memory()`."""
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        _ = value^
        return Effect[A, MerError[E], R].refused(mem_err^, _mer_on_memory[E])
    return Effect[A, MerError[E], R].succeed_once[_mer_on_memory[E]](
        value^, mem
    )


def env_fail[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](env: R, var error: MerError[E]) -> Effect[A, MerError[E], R]:
    """Lift `error` into a failing `Effect[A, MerError[E], R]` using `env.memory()`."""
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        _ = error^
        return Effect[A, MerError[E], R].refused(mem_err^, _mer_on_memory[E])
    return Effect[A, MerError[E], R].fail_once[_mer_on_memory[E]](error^, mem)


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
        RegionAllocator if (Self.Extensions & MER_EXT_TRACING)
        != 0 else NoneType
    )
    comptime TracingBackendField: Movable & Deinitable = (
        RustTracingBackend if (Self.Extensions & MER_EXT_TRACING)
        != 0 else NoneType
    )
    comptime OtelAllocField: Movable & Deinitable = (
        RegionAllocator if (Self.Extensions & MER_EXT_OTEL) != 0 else NoneType
    )
    comptime OtelBackendField: Movable & Deinitable = (
        OtelBackend if (Self.Extensions & MER_EXT_OTEL) != 0 else NoneType
    )
    comptime TracerSvcField: Movable & Deinitable = (
        Tracer[OtelTracingAdapter] if (Self.Extensions & MER_EXT_OTEL)
        != 0 else NoneType
    )
    comptime LoggerSvcField: Movable & Deinitable = (
        Logger[OtelLoggingAdapter] if (Self.Extensions & MER_EXT_OTEL)
        != 0 else NoneType
    )
    comptime OtelRecorderField: Movable & Deinitable = (
        OtelMetricRecorder if (Self.Extensions & MER_EXT_OTEL)
        != 0 else NoneType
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
        RegionAllocator if (Self.Extensions & MER_EXT_IDENTITY)
        != 0 else NoneType
    )
    comptime IdentityHandleField: Movable & Deinitable = (
        IdentityHandle[Self.IdCaps, Self.IdPolicies] if (
            Self.Extensions & MER_EXT_IDENTITY
        )
        != 0 else NoneType
    )
    comptime WebRtField: Movable & Deinitable = (
        WebRuntimeHandle if (Self.Extensions & MER_EXT_WEB_SECURITY)
        != 0 else NoneType
    )
    comptime PromHostField: Movable & Deinitable = (
        PrometheusHost if (Self.Extensions & MER_EXT_PROMETHEUS)
        != 0 else NoneType
    )
    comptime CacheAllocField: Movable & Deinitable = (
        RegionAllocator if (Self.Extensions & MER_CACHE_SEG_MASK)
        != 0 else NoneType
    )
    comptime OutputCacheField: Movable & Deinitable = (
        OutputCache if (Self.Extensions & MER_EXT_OUTPUT_CACHE)
        != 0 else NoneType
    )
    comptime CatalogField: Movable & Deinitable = (
        CatalogRuntime if (Self.Extensions & MER_EXT_LOCALE) != 0 else NoneType
    )
    comptime AvailabilityField: Movable & Deinitable = (
        PreparedAvailability if (Self.Extensions & MER_EXT_AVAILABILITY)
        != 0 else NoneType
    )
    comptime RateLimiterField: Movable & Deinitable = (
        RateLimiter if (Self.Extensions & MER_EXT_RATE_LIMIT) != 0 else NoneType
    )
    comptime TrackerField: Movable & Deinitable = (
        OperationTracker if (Self.Extensions & MER_EXT_DASHBOARD)
        != 0 else NoneType
    )
    comptime SamplerField: Movable & Deinitable = (
        RuntimeSampler if (Self.Extensions & MER_EXT_DASHBOARD)
        != 0 else NoneType
    )
    comptime DashboardField: Movable & Deinitable = (
        ProtectedDashboard if (Self.Extensions & MER_EXT_DASHBOARD)
        != 0 else NoneType
    )
    comptime TasksField: Movable & Deinitable = (
        MAXCPUProvider[Self.TaskWidth] if (Self.Extensions & MER_EXT_MAX_TASKS)
        != 0 else NoneType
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
    # Optional startup-built ASGI route table shared across all requests (0 per-request rebuild)
    var route_table: Optional[AsgiRouteTable]

    @staticmethod
    @inline(.always)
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
        var route_table: Optional[AsgiRouteTable] = None,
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
        self.route_table = route_table^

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
    HasMerRequest,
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
    var _request: Optional[SlotLease[MerRequestState]]
    var _parent_requests: List[SlotLease[MerRequestState]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.AppState]()

    def __init__(
        out self,
        var services: Self.SharedServices,
        var cancel: RunCancellation,
        conn: Optional[AsgiConnection] = None,
        var request_state: Optional[
            SlotLease[MerRequestState]
        ] = None,
    ):
        validate_extension_dependencies[Self.Extensions]()
        require_owned_capture[Self.AppState]()
        comptime assert (
            Self.TaskWidth > 0
        ), "MerEnv TaskWidth must be strictly positive"
        self.services = services^
        self.cancel = cancel^
        self.conn = conn
        self._request = request_state^
        self._parent_requests = List[
            SlotLease[MerRequestState]
        ]()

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
        """Clone shared host services for a forked child fiber (`_request` stays `None` so
        child fibers NEVER alias mutable per-request state or `MerDbSession`).
        """
        return Self(
            self.services.try_clone(), self.cancel.try_clone(), self.conn, None
        )

    def snapshot_host_services(self) raises MemoryError -> Self.SharedServices:
        return self.services.try_clone()

    @staticmethod
    def bind_request(
        services: Self.SharedServices,
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        return Self(services.try_clone(), cancel^, connection, None)

    # -----------------------------------------------------------------------
    # Per-Request Linear `MerRequestState` Attachment & Access (`HasMerRequest`)
    # -----------------------------------------------------------------------

    def attach_request(
        mut self, var request: MerRequest, subrequest_depth: Int = 0
    ) raises MemoryError -> Optional[
        SlotLease[MerRequestState]
    ]:
        """Lease a `MerRequestState` slot from `control_mem`, bind it on `self`, and return any
        previous lease (supporting nested `invoke_subrequest` cleanly).
        """
        var reserved = self.control_memory().reserve[
            MerRequestState
        ]()
        var leased = reserved^.initialize(
            MerRequestState(request^, subrequest_depth)
        )
        var prev = self._request^
        self._request = Optional(leased^)
        return prev^

    def attach_request_state(
        mut self,
        var lease: Optional[SlotLease[MerRequestState]],
    ) -> Optional[SlotLease[MerRequestState]]:
        """Swap a leased `MerRequestState` into `self` and return the prior lease."""
        var prev = self._request^
        self._request = lease^
        return prev^

    def detach_request_state(
        mut self,
    ) -> Optional[SlotLease[MerRequestState]]:
        """Take ownership of the leased `MerRequestState` out of `self`."""
        var prev = self._request^
        self._request = None
        return prev^

    def push_subrequest(mut self, var request: MerRequest) raises MemoryError:
        """Push the active request onto the LIFO subrequest stack and bind `request` in `control_mem`."""
        var next_depth = 1
        if case .some(ref cur) = self._request:
            next_depth = cur.value().subrequest_depth + 1
        var reserved = self.control_memory().reserve[
            MerRequestState
        ]()
        var leased = reserved^.initialize(
            MerRequestState(request^, next_depth)
        )
        var prev = self._request^
        self._request = Optional(leased^)
        if prev:
            self._parent_requests.append(prev.take())

    def pop_subrequest(mut self):
        """Drain finished callbacks on the active subrequest, release its slot, and restore parent."""
        if self._request:
            self._request.value().value().drain_finished_callbacks(
                self.services.value()
            )
            var dropped = self._request^
            self._request = None
            _ = dropped^
        if len(self._parent_requests) > 0:
            self._request = Optional(self._parent_requests.pop())

    def finish_active_request(mut self):
        """Unconditionally drain finished callbacks on the active request and release its `SlotLease`."""
        if self._request:
            self._request.value().value().drain_finished_callbacks(
                self.services.value()
            )
            var dropped = self._request^
            self._request = None
            _ = dropped^

    def has_request_state(self) -> Bool:
        return Bool(self._request)

    def mer_request_state(
        ref self,
    ) -> ref[self] MerRequestState:
        """Borrow the active `MerRequestState` (mutable when `mut self`)."""
        return _rebind[origin_of(self)](self._request.value().value())

    def mer_request(ref self) -> ref[self] MerRequest:
        """Borrow the active `MerRequest` (mutable when `mut self`)."""
        return _rebind[origin_of(self)](self._request.value().value().request)

    def services_ref(ref self) -> ref[self] Self.ServicesType:
        """Borrow the shared host-lifetime `MerServices` bag."""
        return _rebind[origin_of(self)](self.services.value())

    def max_render_bytes(self) -> Int:
        """Return the resolved maximum rendered response size bound."""
        return self.services.value().max_render_bytes

    def max_problem_bytes(self) -> Int:
        """Return the resolved maximum RFC 9457 error response size bound."""
        return self.services.value().max_problem_bytes

    def has_route_table(self) -> Bool:
        """Return True iff a startup-built `AsgiRouteTable` is installed on `MerServices`."""
        return Bool(self.services.value().route_table)

    def route_table(ref self) -> ref[self] AsgiRouteTable:
        """Borrow the startup-built `AsgiRouteTable` from `MerServices`."""
        return _rebind[origin_of(self)](self.services.value().route_table.value())

    def add_response_callback(mut self, cb: MerStateResponseCallback):
        """Register a FIFO Pyramid response callback on the active request."""
        if self._request:
            self._request.value().value().add_response_callback(cb)

    def add_response_callback_with_services[
        cb: MerStateResponseCallbackWithServices[Self.ServicesType],
    ](mut self):
        """Register a FIFO Pyramid response callback with `ref Services` access."""
        if self._request:
            self._request.value().value().add_response_callback_with_services[
                Self.ServicesType, cb
            ]()

    def add_pure_response_callback(mut self, cb: MerStatePureResponseCallback):
        """Register a FIFO pure response callback on the active request."""
        if self._request:
            self._request.value().value().add_pure_response_callback(cb)

    def add_finished_callback(mut self, cb: MerStateFinishedCallback):
        """Register an unconditional FIFO Pyramid finished callback on the active request."""
        if self._request:
            self._request.value().value().add_finished_callback(cb)

    def add_finished_callback_with_services[
        cb: MerStateFinishedCallbackWithServices[Self.ServicesType],
    ](mut self):
        """Register an unconditional FIFO Pyramid finished callback with `ref Services` access."""
        if self._request:
            self._request.value().value().add_finished_callback_with_services[
                Self.ServicesType, cb
            ]()

    def add_pure_finished_callback(mut self, cb: MerStatePureFinishedCallback):
        """Register an unconditional FIFO nullary finished callback on the active request."""
        if self._request:
            self._request.value().value().add_pure_finished_callback(cb)

    def drain_response_callbacks(mut self, mut resp: MerResponse):
        """Drain registered FIFO response callbacks using disjoint request/service fields."""
        if self._request:
            self._request.value().value().drain_response_callbacks(
                resp, self.services.value()
            )

    # -----------------------------------------------------------------------
    # Ergonomic `Effect[A, MerError[E], Self]` Construction Helpers
    # -----------------------------------------------------------------------

    def effect_construction[
        E: Movable & Deinitable = NoneType
    ](self) raises MemoryError -> EffectConstruction[MerError[E], Self]:
        """Clone driver `PreparedMemory` into a ready `EffectConstruction[MerError[E], Self]`."""
        return EffectConstruction[MerError[E], Self](
            self.memory().try_clone(), _mer_on_memory[E]
        )

    def succeed[
        A: Movable & Deinitable, E: Movable & Deinitable = NoneType
    ](self, var value: A) -> Effect[A, MerError[E], Self]:
        """Lift `value` into a pure succeeding `Effect[A, MerError[E], Self]`."""
        return env_succeed[A, E, Self](self, value^)

    def fail[
        A: Movable & Deinitable, E: Movable & Deinitable = NoneType
    ](self, var error: MerError[E]) -> Effect[A, MerError[E], Self]:
        """Lift `error` into a typed failing `Effect[A, MerError[E], Self]`."""
        return env_fail[A, E, Self](self, error^)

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

    def sql(
        ref self,
    ) -> ref[self] SqlClient where (Self.Extensions & MER_EXT_SQL) != 0:
        """Ergonomic alias for `sql_client()` (comptime-gated on `MER_EXT_SQL`)."""
        return _rebind_typed_ref[SqlClient, origin_of(self)](
            self.services.value().sql_client
        )

    def has_dbsession(self) -> Bool where (Self.Extensions & MER_EXT_SQL) != 0:
        """Return True iff `mer_tm` has bound an active `MerDbSession` on this request."""
        if case .some(ref lease) = self._request:
            return lease.value().has_db_session()
        return False

    def dbsession(
        ref self,
    ) raises MerError[NoneType] -> ref[self] MerDbSession where (
        Self.Extensions & MER_EXT_SQL
    ) != 0:
        """Borrow the active Pyramid `MerDbSession` bound by `mer_tm` (comptime-gated on `MER_EXT_SQL`).

        Fails compilation when `MER_EXT_SQL` is not enabled on the `Configurator` (Negative Proof #61).
        """
        guard case .some(ref lease) = self._request else:
            raise MerError[NoneType].config(
                String("MerEnv.dbsession() called without an active request")
            )
        guard case .some(ref sess) = lease.value().db_session else:
            raise MerError[NoneType].config(
                String(
                    "MerEnv.dbsession() called without an active mer_tm"
                    " transaction; include mer_tm() in your Configurator"
                )
            )
        return _rebind[origin_of(self)](sess)

    def doom_dbsession(
        mut self,
    ) where (Self.Extensions & MER_EXT_SQL) != 0:
        """Mark the current `mer_tm` transaction doomed (mirrors `transaction.doom()`)."""
        if self._request:
            self._request.value().value().doom_db_session()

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
