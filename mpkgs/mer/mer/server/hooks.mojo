"""Default server lifecycle/readiness hooks, init context, teardown report, and Effect adapters (`mer.server.hooks`).

Provides:
- `BoundAddress = AsgiBoundAddress` so consumer `on_ready` callbacks never need to import from `asgi`.
- `MerAppInitContext[Ext]` carrying consumer-owned regional memories and runtime handles into `InitAppState`.
- `MerTeardownReport` carrying zero-leak and optional executable-root `ProgramAllocator`/AWS-LC metrics into `OnTeardownReport`.
- Default no-op hooks: `noop_on_ready`, `noop_lifespan_hook`, `noop_configure_extensions`,
  `noop_init_app_state`, `noop_startup_effect`, `noop_shutdown_effect`, `noop_teardown_report`,
  and `noop_fast_sync`.
- Internal `_use_mer_host` driving `OnStartupEffect` -> `OnReady` -> `asgi_wait_for_shutdown`
  -> protected `OnShutdownEffect` via `ensuring` at 0% idle CPU.
- Internal `_mer_env_commit_uncommitted_error` committing uncommitted `MerError[E]` responses using
  the exact runtime `max_problem_bytes` resolved into `MerEnv` (zero compile-time magic byte caps).
"""

from std.builtin.rebind import rebind_var
from effect import (
    Effect,
    EffectConstruction,
    HasCancellation,
    HasMemory,
    PreparedMemory,
    RegionAllocator,
    SharedSlot,
    ensuring,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    ASGI_PENDING,
    ASGI_SCOPE_HTTP,
    AsgiBoundAddress,
    AsgiExtensions,
    AsgiHost,
    AsgiScope,
    CAsgiQuickReply,
    HTTP_UNSTARTED,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HttpResponseHandle,
    asgi_wait_for_shutdown,
)
from effect_server_web import WebRuntimeHandle
from ..app import mer_on_memory_error
from ..config import (
    MER_CACHE_SEG_MASK,
    MER_WEB_SEG_MASK,
    MerEnv,
    MerSegmentLeakEntry,
)
from ..http import MerError, MerResponse, commit_response_to_handle
from ..includes import MerOtelDrainReport


# ---------------------------------------------------------------------------
# 1. Public `BoundAddress`, `MerAppInitContext`, `MerTeardownReport` & No-Op Hooks
# ---------------------------------------------------------------------------

comptime BoundAddress = AsgiBoundAddress


struct MerAppInitContext[Ext: UInt32](Movable):
    """Startup-only regional memory and runtime handle context passed to `InitAppState`.

    All fields draw strictly from the consumer's pre-carved `MerSegments[Ext]` so
    application-owned `AppState` values can prepare regional primitives (`Maintenance`,
    `SessionAdmission`, `ReadThrough`, `DependentReadThrough`, `AtomicRef`, etc.) inside `R`.
    """

    var control_mem: PreparedMemory
    var driver_mem: PreparedMemory
    var payload_alloc: RegionAllocator
    var cache_alloc: Optional[RegionAllocator]
    var web_rt: Optional[WebRuntimeHandle]
    var max_render_bytes: Int
    var max_problem_bytes: Int
    var root_memory_bytes: Int
    var otel_console: Bool

    def __init__(
        out self,
        var control_mem: PreparedMemory,
        var driver_mem: PreparedMemory,
        var payload_alloc: RegionAllocator,
        var cache_alloc: Optional[RegionAllocator] = None,
        var web_rt: Optional[WebRuntimeHandle] = None,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
        root_memory_bytes: Int = 0,
        otel_console: Bool = False,
    ):
        self.control_mem = control_mem^
        self.driver_mem = driver_mem^
        self.payload_alloc = payload_alloc^
        self.cache_alloc = cache_alloc^
        self.web_rt = web_rt^
        self.max_render_bytes = max_render_bytes
        self.max_problem_bytes = max_problem_bytes
        self.root_memory_bytes = root_memory_bytes
        self.otel_console = otel_console

    def control_memory(ref self) -> ref[self] PreparedMemory:
        """Borrow `MerControlSeg` `PreparedMemory` for control-plane slots."""
        return self.control_mem

    def driver_memory(ref self) -> ref[self] PreparedMemory:
        """Borrow `MerAsgiDriverSeg` `PreparedMemory`."""
        return self.driver_mem

    def payload_allocator(ref self) -> ref[self] RegionAllocator:
        """Borrow `MerAsgiPayloadSeg` `RegionAllocator`."""
        return self.payload_alloc

    def cache_allocator(
        ref self,
    ) -> ref[self] RegionAllocator where (Self.Ext & MER_CACHE_SEG_MASK) != 0:
        """Borrow `MerCacheSeg` `RegionAllocator` (requires a cache-segment extension).
        """
        return Pointer[RegionAllocator, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.cache_alloc.value()))
        )[]

    def web_runtime(
        ref self,
    ) -> ref[self] WebRuntimeHandle where (Self.Ext & MER_WEB_SEG_MASK) != 0:
        """Borrow `WebRuntimeHandle` (requires `mer_web_security` or `mer_prometheus`).
        """
        return Pointer[WebRuntimeHandle, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.web_rt.value()))
        )[]


struct MerTeardownReport(Copyable, Movable, UnsafeAuditedCapture):
    """Structured teardown verification snapshot passed to `OnTeardownReport` after 0-leak check.
    """

    var active_segments: Int
    var leaked_bytes: Int
    var program_allocator_enabled: Bool
    var allocation_calls: UInt64
    var refused_calls: UInt64
    var deallocation_calls: UInt64
    var live_payload_bytes: UInt64
    var high_water_payload_bytes: UInt64
    var bootstrap_reserved_bytes: UInt64
    var process_reserved_bytes: UInt64
    var native_aws_lc_allocation_calls: UInt64
    var aws_lc_status: StaticString
    var otel_report: Optional[MerOtelDrainReport]
    var segment_leaks: List[MerSegmentLeakEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerOtelDrainReport.audit_capture()
        MerSegmentLeakEntry.audit_capture()

    def __init__(
        out self,
        active_segments: Int,
        leaked_bytes: Int,
        program_allocator_enabled: Bool,
        allocation_calls: UInt64,
        refused_calls: UInt64,
        deallocation_calls: UInt64,
        live_payload_bytes: UInt64,
        high_water_payload_bytes: UInt64,
        bootstrap_reserved_bytes: UInt64,
        process_reserved_bytes: UInt64,
        native_aws_lc_allocation_calls: UInt64,
        aws_lc_status: StaticString,
        var otel_report: Optional[MerOtelDrainReport] = None,
        var segment_leaks: List[MerSegmentLeakEntry] = List[
            MerSegmentLeakEntry
        ](),
    ):
        self.active_segments = active_segments
        self.leaked_bytes = leaked_bytes
        self.program_allocator_enabled = program_allocator_enabled
        self.allocation_calls = allocation_calls
        self.refused_calls = refused_calls
        self.deallocation_calls = deallocation_calls
        self.live_payload_bytes = live_payload_bytes
        self.high_water_payload_bytes = high_water_payload_bytes
        self.bootstrap_reserved_bytes = bootstrap_reserved_bytes
        self.process_reserved_bytes = process_reserved_bytes
        self.native_aws_lc_allocation_calls = native_aws_lc_allocation_calls
        self.aws_lc_status = aws_lc_status
        self.otel_report = otel_report^
        self.segment_leaks = segment_leaks^

    def __init__(out self, *, copy: Self):
        self.active_segments = copy.active_segments
        self.leaked_bytes = copy.leaked_bytes
        self.program_allocator_enabled = copy.program_allocator_enabled
        self.allocation_calls = copy.allocation_calls
        self.refused_calls = copy.refused_calls
        self.deallocation_calls = copy.deallocation_calls
        self.live_payload_bytes = copy.live_payload_bytes
        self.high_water_payload_bytes = copy.high_water_payload_bytes
        self.bootstrap_reserved_bytes = copy.bootstrap_reserved_bytes
        self.process_reserved_bytes = copy.process_reserved_bytes
        self.native_aws_lc_allocation_calls = (
            copy.native_aws_lc_allocation_calls
        )
        self.aws_lc_status = copy.aws_lc_status
        var ot: Optional[MerOtelDrainReport] = None
        if case .some(ref r) = copy.otel_report:
            ot = r.copy()
        self.otel_report = ot^
        self.segment_leaks = copy.segment_leaks.copy()


def noop_on_ready(addr: BoundAddress):
    """Default no-op readiness callback invoked once the ASGI TCP listener has bound.
    """
    _ = addr


def noop_on_ready_with_env[
    R: HasMemory & Deinitable
](addr: BoundAddress, mut env: R):
    """Default no-op env-aware readiness callback invoked right after `OnStartupEffect`.
    """
    _ = addr
    _ = env


def noop_lifespan_hook[R: HasMemory & Deinitable](mut env: R):
    """Default no-op ASGI lifespan startup or shutdown hook."""
    _ = env


def noop_configure_extensions[
    R: HasMemory & Deinitable
](mut exts: AsgiExtensions, mut env: R) raises:
    """Default no-op hook invoked after built-in extension setup and before server start.
    """
    _ = exts
    _ = env


def noop_init_app_state[
    Ext: UInt32,
    E: Movable & Deinitable,
    AppState: Movable & Deinitable = NoneType,
](ctx: MerAppInitContext[Ext]) raises MerError[E] -> AppState:
    """Default no-op `AppState` initializer; fails at compile time if `AppState != NoneType`.
    """
    comptime assert AppState == NoneType, (
        "make_server: InitAppState=... is required when Cfg configures"
        " with_app_state[T]()"
    )
    _ = ctx
    return rebind_var[AppState](NoneType())


def _touch_init_app_state[
    Ext: UInt32,
    E: Movable & Deinitable,
    AppState: Movable & Deinitable,
](init_fn: def(MerAppInitContext[Ext]) thin raises MerError[E] -> AppState):
    """Force compile-time specialization of `InitAppState` at `make_server` / `MerServer` construction.
    """
    _ = init_fn


def noop_startup_effect[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](mut env: R) -> Effect[NoneType, MerError[E], R]:
    """Default no-op async startup Effect invoked on the live runtime before `OnReady`.
    """
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    return Effect[NoneType, MerError[E], R].succeed[mer_on_memory_error[E]](
        NoneType(), mem
    )


def noop_shutdown_effect[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](mut env: R) -> Effect[NoneType, MerError[E], R]:
    """Default no-op async shutdown Effect invoked after shutdown signal and before host drain.
    """
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    return Effect[NoneType, MerError[E], R].succeed[mer_on_memory_error[E]](
        NoneType(), mem
    )


def noop_teardown_report(report: MerTeardownReport):
    """Default no-op callback invoked after segment teardown and 0-leak check.
    """
    _ = report


def noop_fast_sync[
    S: Movable & Deinitable
](
    scope: AsgiScope, services: SharedSlot[S], mut reply: CAsgiQuickReply
) -> Int32:
    """Default no-op Tier-1 fast-sync handler returning `ASGI_PENDING`."""
    _ = scope
    _ = services
    _ = reply
    return ASGI_PENDING


# ---------------------------------------------------------------------------
# 2. Internal `AsgiServer.with_host` Startup, Readiness & Shutdown Effect Adapters
# ---------------------------------------------------------------------------


def _run_mer_startup[
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
    OnStartupEffect: def(mut R) thin -> Effect[NoneType, MerError[E], R],
](ignored_cap: Int, var ignored: NoneType, mut env: R) -> Effect[
    NoneType, MerError[E], R
]:
    _ = ignored_cap
    _ = ignored
    return OnStartupEffect(env)


def _run_mer_shutdown[
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
    OnShutdownEffect: def(mut R) thin -> Effect[NoneType, MerError[E], R],
](ignored_cap: Int, var ignored: NoneType, mut env: R) -> Effect[
    NoneType, MerError[E], R
]:
    _ = ignored_cap
    _ = ignored
    return OnShutdownEffect(env)


def _announce_mer_ready[
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
    OnReady: def(BoundAddress) thin -> None,
    OnShutdownEffect: def(mut R) thin -> Effect[
        NoneType, MerError[E], R
    ] = noop_shutdown_effect[E, R],
    OnReadyWithEnv: def(
        BoundAddress, mut R
    ) thin -> None = noop_on_ready_with_env[R],
](addr: BoundAddress, var ignored: NoneType, mut env: R) -> Effect[
    NoneType, MerError[E], R
]:
    _ = ignored
    var c: EffectConstruction[MerError[E], R]
    var mem: PreparedMemory
    var shutdown_mem: PreparedMemory
    try:
        c = EffectConstruction[MerError[E], R](
            env.asgi_driver_memory().try_clone(), mer_on_memory_error[E]
        )
        mem = env.asgi_driver_memory().try_clone()
        shutdown_mem = env.asgi_driver_memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    OnReady(addr)
    OnReadyWithEnv(addr, env)
    var wait_eff = asgi_wait_for_shutdown[MerError[E], R](c)
    var shutdown_eff = (
        Effect[NoneType, MerError[E], R]
        .succeed[mer_on_memory_error[E]](NoneType(), shutdown_mem)
        .flat_map_with_storage[
            Int,
            NoneType,
            _run_mer_shutdown[E, R, OnShutdownEffect],
        ](c, 0)
    )
    return ensuring[NoneType, MerError[E], R, mer_on_memory_error[E]](
        wait_eff^, shutdown_eff^, mem
    )


def _use_mer_host[
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
    OnReady: def(BoundAddress) thin -> None,
    OnStartupEffect: def(mut R) thin -> Effect[
        NoneType, MerError[E], R
    ] = noop_startup_effect[E, R],
    OnShutdownEffect: def(mut R) thin -> Effect[
        NoneType, MerError[E], R
    ] = noop_shutdown_effect[E, R],
    OnReadyWithEnv: def(
        BoundAddress, mut R
    ) thin -> None = noop_on_ready_with_env[R],
](
    host: AsgiHost,
    construction: EffectConstruction[MerError[E], R],
) -> Effect[
    NoneType, MerError[E], R
]:
    var mem: PreparedMemory
    try:
        mem = construction.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    return (
        Effect[NoneType, MerError[E], R]
        .succeed[mer_on_memory_error[E]](NoneType(), mem)
        .flat_map_with_storage[
            Int,
            NoneType,
            _run_mer_startup[E, R, OnStartupEffect],
        ](construction, 0)
        .flat_map_with_storage[
            BoundAddress,
            NoneType,
            _announce_mer_ready[
                E, R, OnReady, OnShutdownEffect, OnReadyWithEnv
            ],
        ](construction, host.address())
    )


# ---------------------------------------------------------------------------
# 3. Runtime `MerEnv`-Aware Uncommitted Error Policy Handler (Zero Magic Caps)
# ---------------------------------------------------------------------------


struct _MerEnvErrCapture[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var err: MerError[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, var err: MerError[Self.E]):
        self.err = err^

    def take_error(deinit self) -> MerError[Self.E]:
        return self.err^


def _run_mer_env_commit_uncommitted_error[
    E: Movable & Deinitable,
    Ext: UInt32,
    IdCaps: UInt32,
    IdPolicies: UInt32,
    TaskWidth: Int,
    MaxHeaders: Int,
    AppState: Movable & Deinitable = NoneType,
](
    var cap: _MerEnvErrCapture[E],
    var ignored: NoneType,
    mut env: MerEnv[Ext, IdCaps, IdPolicies, TaskWidth, AppState],
) -> Effect[
    NoneType,
    MerError[E],
    MerEnv[Ext, IdCaps, IdPolicies, TaskWidth, AppState],
]:
    comptime EnvType = MerEnv[Ext, IdCaps, IdPolicies, TaskWidth, AppState]
    _ = ignored
    var err = cap^.take_error()
    var ctrl: PreparedMemory
    var pay: RegionAllocator
    try:
        ctrl = env.memory().try_clone()
        pay = env.asgi_payload_allocator().try_clone()
    except mem_err:
        _ = err^
        return Effect[NoneType, MerError[E], EnvType].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var maybe_conn = env.asgi_connection()
    if not maybe_conn:
        _ = err^
        return Effect[NoneType, MerError[E], EnvType].succeed[
            mer_on_memory_error[E]
        ](NoneType(), ctrl)
    var conn = maybe_conn.value()
    var scope = conn.scope()
    if scope.kind() != ASGI_SCOPE_HTTP:
        _ = err^
        return Effect[NoneType, MerError[E], EnvType].succeed[
            mer_on_memory_error[E]
        ](NoneType(), ctrl)
    var max_problem_bytes = env.svc().max_problem_bytes
    var http_err = err.to_http_error()
    _ = err^
    var resp: MerResponse
    if max_problem_bytes > 0:
        try:
            resp = MerResponse.from_http_error(
                http_err, pay, max_problem_bytes, as_problem_json=True
            )
        except asgi_err:
            _ = asgi_err
            resp = MerResponse.text(
                String(http_err.title), http_err.status_code
            )
    else:
        resp = MerResponse.text(String(http_err.title), http_err.status_code)
    var handle = HttpResponseHandle[HTTP_UNSTARTED].begin(conn)
    return commit_response_to_handle[E, EnvType, MaxHeaders](
        resp^, handle^, ctrl, pay
    )


def _mer_env_commit_uncommitted_error[
    E: Movable & Deinitable,
    Ext: UInt32,
    IdCaps: UInt32,
    IdPolicies: UInt32,
    TaskWidth: Int,
    MaxHeaders: Int,
    AppState: Movable & Deinitable = NoneType,
](
    var err: MerError[E],
    construction: EffectConstruction[
        MerError[E], MerEnv[Ext, IdCaps, IdPolicies, TaskWidth, AppState]
    ],
) -> Effect[
    NoneType,
    MerError[E],
    MerEnv[Ext, IdCaps, IdPolicies, TaskWidth, AppState],
]:
    """Commit an uncommitted `MerError[E]` using `env.svc().max_problem_bytes` from `MerResolvedPlan`.
    """
    comptime assert MaxHeaders > 0, "MaxHeaders must be > 0"
    comptime EnvType = MerEnv[Ext, IdCaps, IdPolicies, TaskWidth, AppState]
    var storage: PreparedMemory
    try:
        storage = construction.memory().try_clone()
    except mem_err:
        _ = err^
        return Effect[NoneType, MerError[E], EnvType].refused(
            mem_err^, mer_on_memory_error[E]
        )
    return (
        Effect[NoneType, MerError[E], EnvType]
        .succeed[mer_on_memory_error[E]](NoneType(), storage)
        .flat_map_once_with_storage[
            _MerEnvErrCapture[E],
            NoneType,
            _run_mer_env_commit_uncommitted_error[
                E, Ext, IdCaps, IdPolicies, TaskWidth, MaxHeaders, AppState
            ],
        ](construction, _MerEnvErrCapture[E](err^))
    )
