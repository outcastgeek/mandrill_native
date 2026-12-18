"""`@mpkgs/mer` ASGI 3.0 application runtime (`MerApp[Cfg]`, `make_asgi_app`, `MerRuntimeOptions`).

Bridges a compile-time-verified `CommittedConfigurator` onto `mpkgs/asgi.AsgiServer` with:
- Exact consumer-supplied `MerSegmentPlan`, `AsgiHostCapacities`, `AsgiTokioConfig`, and
  `AsgiRustSegmentBudget` (zero library-invented byte caps or silent clamps).
- Authoritative Axum `AsgiRouteTable` mounting via `MerUrlDispatcher`.
- Per-request `SlotLease[MerRequestState]` attachment in `MerEnv` wrapped in
  `wrap_request_lifecycle_ensuring` so FIFO `finished_callbacks` ALWAYS drain and slots
  ALWAYS return cleanly on every exit path (0 leaked bytes!).
- Automatic `ApplicationCreatedEvent` firing at Lifespan startup.
- Linear `HttpResponseHandle[HttpPhase.unstarted]` auto-commitment via `commit_response_to_handle`
  and enforced WebSocket `permission=` dispatch via `dispatch_bound_ws`.
"""

from std.ffi import c_size_t
from effect import (
    Effect,
    EffectConstruction,
    Exit,
    HasCancellation,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    RegionAllocator,
    RunCancellation,
    SealedPlan,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    ASGI_SCOPE_HTTP,
    ASGI_SCOPE_LIFESPAN,
    ASGI_SCOPE_WEBSOCKET,
    AsgiConnection,
    AsgiError,
    AsgiExtensions,
    AsgiHostCapacities,
    AsgiPolicy,
    AsgiRouteTable,
    AsgiRustDemand,
    AsgiRustSegmentBudget,
    AsgiScope,
    AsgiServer,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    CAsgiQuickReply,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HostPolicy,
    HttpPhase,
    HttpResponseHandle,
    TokioSleepingClock,
    WsPhase,
    asgi_run_lifespan,
    run_effect_exit,
)
from .config import (
    HasMerRequest,
    MER_EXT_NONE,
    MerBudgetError,
    MerConfigSpec,
    MerEnv,
    MerIntrospector,
    MerSegmentPlan,
    MerSegments,
    MerServices,
    carve_mer_segments,
    check_mer_zero_leaks,
    validate_asgi_rust_demand,
    validate_committed_config,
)
from .events import (
    ApplicationCreatedEvent,
    notify_configured_application_created,
)
from .http import (
    HttpError,
    MerError,
    MerRequest,
    MerResponse,
    MerResponseDraft,
    commit_response_to_handle,
)
from .dispatch import (
    dispatch_bound_ws,
    dispatch_configured_pipeline,
    try_dispatch_bound_static_or_i18n,
)
from .routing import MerUrlDispatcher, mount_asgi_table
from .tweens import wrap_request_lifecycle_ensuring
from .views import (
    MerEnvHandler,
    MerExceptionDispatcher,
    MerWebSocketSession,
    mer_deny_websocket,
)


# ---------------------------------------------------------------------------
# 1. Consumer-supplied runtime options (zero magic defaults / zero clamps)
# ---------------------------------------------------------------------------


@fieldwise_init
struct MerRuntimeOptions(Copyable, Movable, UnsafeAuditedCapture):
    """Explicit consumer-owned runtime configuration for `MerApp` ASGI execution.
    """

    var bind_address: String
    var root_path: String
    var host_capacities: AsgiHostCapacities
    var host_policy: HostPolicy
    var tokio_config: AsgiTokioConfig
    var rust_budget: AsgiRustSegmentBudget
    var segment_plan: MerSegmentPlan

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def validate[Extensions: UInt32](self) raises MerBudgetError:
        """Validate consumer-supplied bind address, host capacities, and segment plan.
        """
        if len(self.bind_address.as_bytes()) == 0:
            raise MerBudgetError.invalid_layout(
                StaticString("bind_address must be non-empty"),
                StaticString("MerRuntimeOptions"),
            )
        if not self.tokio_config.is_valid():
            raise MerBudgetError.invalid_layout(
                StaticString("tokio_config is invalid"),
                StaticString("MerRuntimeOptions"),
            )
        self.segment_plan.validate[Extensions]()


# ---------------------------------------------------------------------------
# 2. Canonical Effect Error Lifting & Default Uncommitted-Error Handler
# ---------------------------------------------------------------------------


def mer_on_memory_error[
    E: Movable & Deinitable
](err: MemoryError) -> MerError[E]:
    return MerError[E].from_memory(err)


def mer_on_asgi_error[E: Movable & Deinitable](err: AsgiError) -> MerError[E]:
    return MerError[E].from_asgi(err)


struct _ErrCapture[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var err: MerError[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, var err: MerError[Self.E]):
        self.err = err^

    def take_error(deinit self) -> MerError[Self.E]:
        return self.err^


def _run_commit_uncommitted_error[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    MaxHeaders: Int,
    MaxProblemBytes: Int,
](
    var cap: _ErrCapture[E],
    var ignored: NoneType,
    mut env: R,
) -> Effect[
    NoneType, MerError[E], R
]:
    _ = ignored
    var err = cap^.take_error()
    var ctrl: PreparedMemory
    var pay: RegionAllocator
    try:
        ctrl = env.memory().try_clone()
        pay = env.asgi_payload_allocator().try_clone()
    except mem_err:
        _ = err^
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var maybe_conn = env.asgi_connection()
    if not maybe_conn:
        _ = err^
        return Effect[NoneType, MerError[E], R].succeed[mer_on_memory_error[E]](
            NoneType(), ctrl
        )
    var conn = maybe_conn.value()
    var scope = conn.scope()
    if scope.kind() != ASGI_SCOPE_HTTP:
        _ = err^
        return Effect[NoneType, MerError[E], R].succeed[mer_on_memory_error[E]](
            NoneType(), ctrl
        )
    var http_err = err.to_http_error()
    _ = err^
    var resp: MerResponse
    try:
        resp = MerResponse.from_http_error(
            http_err, pay, MaxProblemBytes, as_problem_json=True
        )
    except asgi_err:
        _ = asgi_err
        resp = MerResponse.text(String(http_err.title), http_err.status_code)
    var handle = HttpResponseHandle[HttpPhase.unstarted].begin(conn)
    return commit_response_to_handle[E, R, MaxHeaders](
        resp^, handle^, ctrl, pay
    )


def _mer_commit_uncommitted_error[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    MaxHeaders: Int,
    MaxProblemBytes: Int,
](
    var err: MerError[E],
    construction: EffectConstruction[MerError[E], R],
) -> Effect[NoneType, MerError[E], R]:
    """Commit an uncommitted `MerError[E]` as a typed HTTP/RFC 9457 error response.
    """
    comptime assert MaxHeaders > 0, "MaxHeaders must be > 0"
    comptime assert MaxProblemBytes > 0, "MaxProblemBytes must be > 0"
    var storage: PreparedMemory
    try:
        storage = construction.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    return (
        Effect[NoneType, MerError[E], R]
        .succeed[mer_on_memory_error[E]](NoneType(), storage)
        .flat_map_once_with_storage[
            _ErrCapture[E],
            NoneType,
            _run_commit_uncommitted_error[E, R, MaxHeaders, MaxProblemBytes],
        ](construction, _ErrCapture[E](err^))
    )


def mer_asgi_policy[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    MaxHeaders: Int,
    MaxProblemBytes: Int,
](
    host_policy: HostPolicy,
    on_exit: Optional[
        def(var Exit[NoneType, MerError[E]], AsgiScope) thin -> None
    ] = None,
) -> AsgiPolicy[MerError[E], R]:
    """Construct the canonical `AsgiPolicy[MerError[E], R]` for a `MerApp`."""
    return AsgiPolicy[MerError[E], R](
        host=host_policy,
        native_error=mer_on_asgi_error[E],
        on_error=_mer_commit_uncommitted_error[
            E, R, MaxHeaders, MaxProblemBytes
        ],
        on_exit=on_exit,
    )


def mer_asgi_policy_with_on_error[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
](
    host_policy: HostPolicy,
    on_error: def(
        var MerError[E], EffectConstruction[MerError[E], R]
    ) thin -> Effect[NoneType, MerError[E], R],
    on_exit: Optional[
        def(var Exit[NoneType, MerError[E]], AsgiScope) thin -> None
    ] = None,
) -> AsgiPolicy[MerError[E], R]:
    """Construct `AsgiPolicy[MerError[E], R]` using a custom uncommitted-error handler.
    """
    return AsgiPolicy[MerError[E], R](
        host=host_policy,
        native_error=mer_on_asgi_error[E],
        on_error=on_error,
        on_exit=on_exit,
    )


# ---------------------------------------------------------------------------
# 3. Universal ASGI 3.0 Dispatch Bridge (`HTTP` + `Lifespan` + `WebSocket`)
# ---------------------------------------------------------------------------

comptime MerWsEnvDispatcher[
    E: Movable & Deinitable, R: HasMerRequest & HasAsgiRequest & Deinitable
] = def(mut R) thin -> Effect[NoneType, MerError[E], R]


def _noop_lifespan_hook[R: HasMemory & Deinitable](mut env: R):
    _ = env


def _startup_with_app_created[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
    OnStartup: def(mut R) thin -> None,
](mut env: R):
    """Fire configured `ApplicationCreated` subscribers alongside user `OnStartup`."""
    notify_configured_application_created[Cfg](
        ApplicationCreatedEvent.from_config[Cfg]()
    )
    OnStartup(env)


def _default_deny_ws_dispatcher[
    E: Movable & Deinitable,
    R: HasMerRequest & HasAsgiRequest & Deinitable,
](mut env: R) -> Effect[NoneType, MerError[E], R]:
    var construction: EffectConstruction[MerError[E], R]
    try:
        construction = EffectConstruction[MerError[E], R](
            env.memory().try_clone(), mer_on_memory_error[E]
        )
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var maybe_conn = env.asgi_connection()
    if not maybe_conn:
        return Effect[NoneType, MerError[E], R].succeed_once[
            mer_on_memory_error[E]
        ](NoneType(), env.memory())
    var session = MerWebSocketSession[WsPhase.connecting].begin(
        maybe_conn.value()
    )
    return mer_deny_websocket[E, R](
        session^, construction, code=UInt16(4404), reason=StaticString("Not Found")
    )


struct _DispatchCapture(Movable, UnsafeAuditedCapture):
    """Startup-once compiled URL dispatcher and resolved request bounds shared read-only across requests.
    """

    var dispatcher: SharedSlot[MerUrlDispatcher]
    var max_render_bytes: Int
    var max_problem_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[MerUrlDispatcher]]()

    def __init__(
        out self,
        var dispatcher: SharedSlot[MerUrlDispatcher],
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ):
        self.dispatcher = dispatcher^
        self.max_render_bytes = max_render_bytes
        self.max_problem_bytes = max_problem_bytes


struct _CommitCap(Movable, UnsafeAuditedCapture):
    var conn: AsgiConnection

    @staticmethod
    @inline(.always)
    def audit_capture():
        AsgiConnection.audit_capture()

    def __init__(out self, conn: AsgiConnection):
        self.conn = conn


def _commit_mer_response[
    E: Movable & Deinitable,
    R: HasMerRequest & HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    MaxHeaders: Int,
](
    var cap: _CommitCap,
    var resp: MerResponse,
    mut run_env: R,
) -> Effect[
    NoneType, MerError[E], R
]:
    var merged = resp^
    if run_env.has_request_state():
        if not run_env.mer_request().response.is_empty():
            var draft = run_env.mer_request().response.copy()
            run_env.mer_request().response = MerResponseDraft()
            merged = merged^.merge_draft(draft)
    var run_ctrl: PreparedMemory
    var run_pay: RegionAllocator
    try:
        run_ctrl = run_env.memory().try_clone()
        run_pay = run_env.asgi_payload_allocator().try_clone()
    except mem_err:
        _ = merged^
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var handle = HttpResponseHandle[HttpPhase.unstarted].begin(cap.conn)
    return commit_response_to_handle[E, R, MaxHeaders](
        merged^, handle^, run_ctrl, run_pay
    )


def _on_mer_scope[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    HttpHandler: MerEnvHandler[E, R],
    MaxHeaders: Int,
    WsDispatcher: MerWsEnvDispatcher[E, R],
    OnStartup: def(mut R) thin -> None,
    OnShutdown: def(mut R) thin -> None,
](
    cap: _DispatchCapture,
    var ignored: NoneType,
    mut env: R,
) -> Effect[
    NoneType, MerError[E], R
]:
    _ = ignored
    var ctrl: PreparedMemory
    var pay: RegionAllocator
    try:
        ctrl = env.memory().try_clone()
        pay = env.asgi_payload_allocator().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    var eff_c: EffectConstruction[MerError[E], R]
    try:
        eff_c = EffectConstruction[MerError[E], R](
            ctrl.try_clone(), mer_on_memory_error[E]
        )
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )

    var maybe_conn = env.asgi_connection()
    if not maybe_conn:
        return Effect[NoneType, MerError[E], R].from_result_once_with_storage(
            eff_c,
            Outcome[NoneType, MerError[E]].failure(
                MerError[E].from_asgi(AsgiError.invalid())
            ),
        )
    var conn = maybe_conn.value()
    var scope = conn.scope()
    var kind = scope.kind()

    if kind == ASGI_SCOPE_LIFESPAN:
        return asgi_run_lifespan[
            MerError[E],
            R,
            mer_on_asgi_error[E],
            mer_on_memory_error[E],
            _startup_with_app_created[Cfg, R, OnStartup],
            OnShutdown,
        ](eff_c)

    if kind == ASGI_SCOPE_WEBSOCKET:
        var ws_req: MerRequest
        try:
            ws_req = MerRequest.from_asgi(
                scope,
                conn,
                ctrl,
                pay,
                max_render_bytes=cap.max_render_bytes,
                max_problem_bytes=cap.max_problem_bytes,
            )
            _ = cap.dispatcher.value().dispatch_request(ws_req)
            var prev = env.attach_request(ws_req^)
            _ = prev^
        except mem_err:
            return Effect[NoneType, MerError[E], R].refused(
                mem_err^, mer_on_memory_error[E]
            )
        var ws_eff = WsDispatcher(env)
        return wrap_request_lifecycle_ensuring[NoneType, E, R](eff_c, ws_eff^)

    if kind == ASGI_SCOPE_HTTP:
        var maybe_static = try_dispatch_bound_static_or_i18n[Cfg, E, R](
            scope, eff_c
        )
        if maybe_static:
            return maybe_static.take()
        var req: MerRequest
        try:
            req = MerRequest.from_asgi(
                scope,
                conn,
                ctrl,
                pay,
                max_render_bytes=cap.max_render_bytes,
                max_problem_bytes=cap.max_problem_bytes,
            )
            _ = cap.dispatcher.value().dispatch_request(req)
            var prev = env.attach_request(req^)
            _ = prev^
        except mem_err:
            return Effect[NoneType, MerError[E], R].refused(
                mem_err^, mer_on_memory_error[E]
            )
        var handler_eff = HttpHandler(env)
        var committed = handler_eff^.flat_map_once_with_storage[
            _CommitCap, NoneType, _commit_mer_response[E, R, MaxHeaders]
        ](eff_c, _CommitCap(conn))
        return wrap_request_lifecycle_ensuring[NoneType, E, R](
            eff_c, committed^
        )

    return Effect[NoneType, MerError[E], R].from_result_once_with_storage(
        eff_c,
        Outcome[NoneType, MerError[E]].failure(
            MerError[E].from_asgi(AsgiError.invalid())
        ),
    )


def build_mer_asgi_effect[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    HttpHandler: MerEnvHandler[E, R],
    MaxHeaders: Int,
    WsDispatcher: MerWsEnvDispatcher[E, R] = _default_deny_ws_dispatcher[E, R],
    OnStartup: def(mut R) thin -> None = _noop_lifespan_hook[R],
    OnShutdown: def(mut R) thin -> None = _noop_lifespan_hook[R],
](
    construction: EffectConstruction[MerError[E], R],
    max_render_bytes: Int = 0,
    max_problem_bytes: Int = 0,
    var mounted_table: Optional[AsgiRouteTable] = None,
) -> Effect[NoneType, MerError[E], R]:
    """Build the single reusable `Effect[NoneType, MerError[E], R]` ASGI 3.0 application."""
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    comptime assert MaxHeaders > 0, "MaxHeaders must be > 0"
    var url_disp: MerUrlDispatcher
    try:
        url_disp = MerUrlDispatcher.from_config[Cfg, E]()
    except cfg_err:
        _ = mounted_table^
        return Effect[NoneType, MerError[E], R].from_result_once_with_storage(
            construction, Outcome[NoneType, MerError[E]].failure(cfg_err^)
        )
    if case .some(var tbl) = mounted_table^:
        url_disp.set_asgi_table(tbl^)
    var storage: PreparedMemory
    var shared_disp: SharedSlot[MerUrlDispatcher]
    try:
        storage = construction.memory().try_clone()
        var reserved = construction.memory().reserve[MerUrlDispatcher]()
        shared_disp = reserved^.initialize(url_disp^).share()
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, mer_on_memory_error[E]
        )
    return (
        Effect[NoneType, MerError[E], R]
        .succeed[mer_on_memory_error[E]](NoneType(), storage)
        .flat_map_with_storage[
            _DispatchCapture,
            NoneType,
            _on_mer_scope[
                Cfg,
                E,
                R,
                HttpHandler,
                MaxHeaders,
                WsDispatcher,
                OnStartup,
                OnShutdown,
            ],
        ](
            construction,
            _DispatchCapture(shared_disp^, max_render_bytes, max_problem_bytes),
        )
    )


# ---------------------------------------------------------------------------
# 4. `MerApp[Cfg, E]` & `make_asgi_app` (Pyramid Application Entrypoint)
# ---------------------------------------------------------------------------


struct MerApp[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable = NoneType,
](Movable, UnsafeAuditedCapture):
    """Compiled Pyramid application over a compile-time-verified `CommittedConfigurator`."""

    comptime Env = MerEnv[
        Self.Cfg.ExtensionsMask,
        Self.Cfg.IdentityCapsMask,
        Self.Cfg.IdentityPoliciesMask,
        Self.Cfg.TaskWidthValue,
        Self.Cfg.AppStateType,
    ]
    comptime Introspector = MerIntrospector[
        Self.Cfg.ActionsType, Self.Cfg.ExtensionsMask
    ]

    var dispatcher: MerUrlDispatcher
    var exceptions: MerExceptionDispatcher

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self) raises MerError[Self.E]:
        validate_committed_config[
            Self.Cfg.ActionsType, Self.Cfg.ExtensionsMask
        ]()
        self.dispatcher = MerUrlDispatcher.from_config[Self.Cfg, Self.E]()
        self.exceptions = MerExceptionDispatcher.from_config[Self.Cfg]()

    @staticmethod
    def introspector() -> Self.Introspector:
        validate_committed_config[
            Self.Cfg.ActionsType, Self.Cfg.ExtensionsMask
        ]()
        return Self.Introspector()

    def build_server[
        R: HasMerRequest
        & HasCancellation
        & HasTokioRuntime
        & HasAsgiHostMemory
        & HasAsgiPayloadMemory
        & HasAsgiRequest
        & HasAsgiRequestBinding
        & Deinitable,
        HttpHandler: MerEnvHandler[Self.E, R],
        MaxHeaders: Int,
        MaxProblemBytes: Int,
        WsDispatcher: MerWsEnvDispatcher[
            Self.E, R
        ] = _default_deny_ws_dispatcher[Self.E, R],
        OnStartup: def(mut R) thin -> None = _noop_lifespan_hook[R],
        OnShutdown: def(mut R) thin -> None = _noop_lifespan_hook[R],
    ](
        self,
        options: MerRuntimeOptions,
        construction: EffectConstruction[MerError[Self.E], R],
        var extensions: Optional[AsgiExtensions] = None,
        on_exit: Optional[
            def(var Exit[NoneType, MerError[Self.E]], AsgiScope) thin -> None
        ] = None,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
        var mounted_table: Optional[AsgiRouteTable] = None,
    ) -> AsgiServer[MerError[Self.E], R]:
        """Construct the inert `AsgiServer[MerError[E], R]` bound to `HttpHandler`."""
        var app_eff = build_mer_asgi_effect[
            Self.Cfg,
            Self.E,
            R,
            HttpHandler,
            MaxHeaders,
            WsDispatcher,
            OnStartup,
            OnShutdown,
        ](
            construction,
            max_render_bytes=max_render_bytes,
            max_problem_bytes=max_problem_bytes,
            mounted_table=mounted_table^,
        )
        var policy = mer_asgi_policy[Self.E, R, MaxHeaders, MaxProblemBytes](
            options.host_policy, on_exit
        )
        return AsgiServer[MerError[Self.E], R](
            options.bind_address.copy(),
            options.host_capacities,
            policy,
            app_eff^,
            extensions^,
            options.root_path.copy(),
        )

    def build_server_with_policy[
        R: HasMerRequest
        & HasCancellation
        & HasTokioRuntime
        & HasAsgiHostMemory
        & HasAsgiPayloadMemory
        & HasAsgiRequest
        & HasAsgiRequestBinding
        & Deinitable,
        HttpHandler: MerEnvHandler[Self.E, R],
        MaxHeaders: Int,
        WsDispatcher: MerWsEnvDispatcher[
            Self.E, R
        ] = _default_deny_ws_dispatcher[Self.E, R],
        OnStartup: def(mut R) thin -> None = _noop_lifespan_hook[R],
        OnShutdown: def(mut R) thin -> None = _noop_lifespan_hook[R],
    ](
        self,
        options: MerRuntimeOptions,
        policy: AsgiPolicy[MerError[Self.E], R],
        construction: EffectConstruction[MerError[Self.E], R],
        var extensions: Optional[AsgiExtensions] = None,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
        fast_sync_addr: c_size_t = c_size_t(0),
        var mounted_table: Optional[AsgiRouteTable] = None,
    ) -> AsgiServer[MerError[Self.E], R]:
        """Construct an inert `AsgiServer[MerError[E], R]` with an explicit `AsgiPolicy` and runtime bounds.
        """
        var app_eff = build_mer_asgi_effect[
            Self.Cfg,
            Self.E,
            R,
            HttpHandler,
            MaxHeaders,
            WsDispatcher,
            OnStartup,
            OnShutdown,
        ](
            construction,
            max_render_bytes=max_render_bytes,
            max_problem_bytes=max_problem_bytes,
            mounted_table=mounted_table^,
        )
        return AsgiServer[MerError[Self.E], R](
            options.bind_address.copy(),
            options.host_capacities,
            policy,
            app_eff^,
            extensions^,
            options.root_path.copy(),
            fast_sync_addr=fast_sync_addr,
        )

    def build_server_with_policy_and_fast_sync[
        R: HasMerRequest
        & HasCancellation
        & HasTokioRuntime
        & HasAsgiHostMemory
        & HasAsgiPayloadMemory
        & HasAsgiRequest
        & HasAsgiRequestBinding
        & Deinitable,
        HttpHandler: MerEnvHandler[Self.E, R],
        MaxHeaders: Int,
        FastSync: def(
            AsgiScope, R.SharedServices, mut CAsgiQuickReply
        ) thin -> Int32,
        WsDispatcher: MerWsEnvDispatcher[
            Self.E, R
        ] = _default_deny_ws_dispatcher[Self.E, R],
        OnStartup: def(mut R) thin -> None = _noop_lifespan_hook[R],
        OnShutdown: def(mut R) thin -> None = _noop_lifespan_hook[R],
    ](
        self,
        options: MerRuntimeOptions,
        policy: AsgiPolicy[MerError[Self.E], R],
        construction: EffectConstruction[MerError[Self.E], R],
        var extensions: Optional[AsgiExtensions] = None,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ) -> AsgiServer[MerError[Self.E], R]:
        """Construct an inert `AsgiServer` wired to a comptime Tier-1 `FastSync` handler."""
        var server = self.build_server_with_policy[
            R, HttpHandler, MaxHeaders, WsDispatcher, OnStartup, OnShutdown
        ](
            options,
            policy,
            construction,
            extensions^,
            max_render_bytes=max_render_bytes,
            max_problem_bytes=max_problem_bytes,
        )
        return server^.with_fast_sync[FastSync]()

    def build_auto_server[
        R: HasMerRequest
        & HasCancellation
        & HasTokioRuntime
        & HasAsgiHostMemory
        & HasAsgiPayloadMemory
        & HasAsgiRequest
        & HasAsgiRequestBinding
        & Deinitable,
        MaxHeaders: Int,
        MaxProblemBytes: Int,
        MaxRenderBytes: Int,
        OnStartup: def(mut R) thin -> None = _noop_lifespan_hook[R],
        OnShutdown: def(mut R) thin -> None = _noop_lifespan_hook[R],
    ](
        self,
        options: MerRuntimeOptions,
        construction: EffectConstruction[MerError[Self.E], R],
        var extensions: Optional[AsgiExtensions] = None,
        on_exit: Optional[
            def(var Exit[NoneType, MerError[Self.E]], AsgiScope) thin -> None
        ] = None,
    ) -> AsgiServer[MerError[Self.E], R]:
        """Construct an inert `AsgiServer[MerError[E], R]` automatically wired to
        `dispatch_configured_pipeline`, `dispatch_bound_ws`, and bound static/i18n sources.
        """
        comptime assert MaxHeaders > 0, "MaxHeaders must be > 0"
        comptime assert MaxProblemBytes > 0, "MaxProblemBytes must be > 0"
        comptime assert MaxRenderBytes > 0, "MaxRenderBytes must be > 0"
        return self.build_server[
            R,
            dispatch_configured_pipeline[
                Self.Cfg, Self.E, R, MaxRenderBytes, MaxProblemBytes
            ],
            MaxHeaders,
            MaxProblemBytes,
            dispatch_bound_ws[Self.Cfg, Self.E, R],
            OnStartup,
            OnShutdown,
        ](options, construction, extensions^, on_exit)

    def build_auto_server_runtime[
        R: HasMerRequest
        & HasCancellation
        & HasTokioRuntime
        & HasAsgiHostMemory
        & HasAsgiPayloadMemory
        & HasAsgiRequest
        & HasAsgiRequestBinding
        & Deinitable,
        MaxHeaders: Int,
        OnStartup: def(mut R) thin -> None = _noop_lifespan_hook[R],
        OnShutdown: def(mut R) thin -> None = _noop_lifespan_hook[R],
    ](
        self,
        options: MerRuntimeOptions,
        policy: AsgiPolicy[MerError[Self.E], R],
        construction: EffectConstruction[MerError[Self.E], R],
        max_render_bytes: Int,
        max_problem_bytes: Int,
        var extensions: Optional[AsgiExtensions] = None,
    ) -> AsgiServer[MerError[Self.E], R]:
        """Construct an inert auto-dispatched `AsgiServer` driven by exact runtime bounds from `MerResolvedPlan`.
        """
        comptime assert MaxHeaders > 0, "MaxHeaders must be > 0"
        return self.build_server_with_policy[
            R,
            dispatch_configured_pipeline[Self.Cfg, Self.E, R, 0, 0],
            MaxHeaders,
            dispatch_bound_ws[Self.Cfg, Self.E, R],
            OnStartup,
            OnShutdown,
        ](
            options,
            policy,
            construction,
            extensions^,
            max_render_bytes=max_render_bytes,
            max_problem_bytes=max_problem_bytes,
        )

    def serve_minimal[
        HttpHandler: MerEnvHandler[Self.E, MerEnv[MER_EXT_NONE]],
        MaxHeaders: Int,
        MaxProblemBytes: Int,
        OnStartup: def(
            mut MerEnv[MER_EXT_NONE]
        ) thin -> None = _noop_lifespan_hook[MerEnv[MER_EXT_NONE]],
        OnShutdown: def(
            mut MerEnv[MER_EXT_NONE]
        ) thin -> None = _noop_lifespan_hook[MerEnv[MER_EXT_NONE]],
    ](
        self,
        options: MerRuntimeOptions,
        enable_asgi_fallback: Bool = True,
    ) raises MerError[Self.E] where (
        Self.Cfg.ExtensionsMask == MER_EXT_NONE
        and Self.Cfg.AppStateType == NoneType
    ):
        """One-call zero-boilerplate runner for minimal `MER_EXT_NONE` Pyramid applications."""
        var asgi_demand: AsgiRustDemand
        try:
            options.validate[MER_EXT_NONE]()
            asgi_demand = validate_asgi_rust_demand(
                options.segment_plan,
                options.tokio_config,
                options.host_capacities,
            )
        except budget_err:
            raise MerError[Self.E].from_budget(budget_err)
        if case .some(asgi_err) = asgi_demand.validate_budget(
            options.rust_budget
        ):
            raise MerError[Self.E].from_asgi(asgi_err)

        var segs: MerSegments[MER_EXT_NONE]
        var sealed: SealedPlan
        try:
            segs, sealed = carve_mer_segments[MER_EXT_NONE](
                options.segment_plan
            )
        except budget_err:
            raise MerError[Self.E].from_budget(budget_err)

        var rust_alloc: RegionAllocator
        var payload_alloc: RegionAllocator
        var driver_mem: PreparedMemory
        var cleanup_mem: PreparedMemory
        var control_mem: PreparedMemory
        try:
            rust_alloc = RegionAllocator(segs.asgi_rust_mem)
            payload_alloc = RegionAllocator(segs.asgi_payload_mem)
            driver_mem = segs.asgi_driver_mem.try_clone()
            cleanup_mem = segs.asgi_cleanup_mem.try_clone()
            control_mem = segs.control_mem.try_clone()
        except mem_err:
            _ = segs^
            _ = sealed^
            raise MerError[Self.E].from_memory(mem_err)

        var asgi_rt: AsgiTokioRuntime
        try:
            asgi_rt = AsgiTokioRuntime.prepare(
                rust_alloc,
                driver_mem,
                options.rust_budget,
                options.tokio_config,
            )
        except asgi_err:
            _ = driver_mem^
            _ = cleanup_mem^
            _ = control_mem^
            _ = rust_alloc^
            _ = payload_alloc^
            _ = segs^
            _ = sealed^
            raise MerError[Self.E].from_asgi(asgi_err)

        var clk: TokioSleepingClock
        var svc_slot: SharedSlot[MerServices[MER_EXT_NONE]]
        var root_cancel: RunCancellation
        var exts: AsgiExtensions
        try:
            clk = TokioSleepingClock(asgi_rt.try_clone())
            var services = MerServices[MER_EXT_NONE].core(
                driver_mem.try_clone(),
                cleanup_mem.try_clone(),
                control_mem.try_clone(),
                rust_alloc.try_clone(),
                payload_alloc.try_clone(),
                asgi_rt.try_clone(),
                clk^,
            )
            svc_slot = MerEnv[MER_EXT_NONE].share_services(
                services^, control_mem
            )
            root_cancel = RunCancellation.prepare(driver_mem)
            exts = AsgiExtensions.create(driver_mem)
        except mem_err:
            _ = asgi_rt^
            _ = driver_mem^
            _ = cleanup_mem^
            _ = control_mem^
            _ = rust_alloc^
            _ = payload_alloc^
            _ = segs^
            _ = sealed^
            raise MerError[Self.E].from_memory(mem_err)

        var mounted_table: Optional[AsgiRouteTable] = None
        try:
            var mounted_disp = mount_asgi_table[Self.Cfg, Self.E](
                exts, driver_mem, enable_asgi_fallback=enable_asgi_fallback
            )
            try:
                mounted_table = mounted_disp.clone_asgi_table()
            except mem_err:
                _ = mounted_disp^
                raise MerError[Self.E].from_memory(mem_err)
            _ = mounted_disp^
        except mount_err:
            _ = mounted_table^
            _ = exts^
            _ = root_cancel^
            _ = svc_slot^
            _ = asgi_rt^
            _ = driver_mem^
            _ = cleanup_mem^
            _ = control_mem^
            _ = rust_alloc^
            _ = payload_alloc^
            _ = segs^
            _ = sealed^
            raise mount_err^

        var env = MerEnv[MER_EXT_NONE](svc_slot^, root_cancel^, None)
        var eff_c: EffectConstruction[MerError[Self.E], MerEnv[MER_EXT_NONE]]
        try:
            eff_c = EffectConstruction[MerError[Self.E], MerEnv[MER_EXT_NONE]](
                driver_mem.try_clone(), mer_on_memory_error[Self.E]
            )
        except mem_err:
            _ = mounted_table^
            _ = env^
            _ = exts^
            _ = asgi_rt^
            _ = driver_mem^
            _ = cleanup_mem^
            _ = control_mem^
            _ = rust_alloc^
            _ = payload_alloc^
            _ = segs^
            _ = sealed^
            raise MerError[Self.E].from_memory(mem_err)
        var server = self.build_server[
            MerEnv[MER_EXT_NONE],
            HttpHandler,
            MaxHeaders,
            MaxProblemBytes,
            _default_deny_ws_dispatcher[Self.E, MerEnv[MER_EXT_NONE]],
            OnStartup,
            OnShutdown,
        ](options, eff_c, Optional(exts^), mounted_table=mounted_table^)
        var run_eff = server^.run[mer_on_memory_error[Self.E]](eff_c)
        var exit = run_effect_exit(run_eff^, env^)
        _ = eff_c^
        _ = asgi_rt^
        _ = driver_mem^
        _ = cleanup_mem^
        _ = control_mem^
        _ = rust_alloc^
        _ = payload_alloc^

        var leaked = check_mer_zero_leaks[MER_EXT_NONE](segs)
        _ = segs^
        _ = sealed^
        if leaked != 0:
            _ = exit^
            raise MerError[Self.E].config(
                String("MerApp minimal teardown detected regional memory leak")
            )
        if not exit.is_success():
            try:
                _ = exit^.take()
            except reason:
                if reason.is_interrupted():
                    _ = reason^
                    return
                if reason.is_expected():
                    var mer_err: MerError[Self.E]
                    try:
                        mer_err = reason^.take_expected()
                    except unexpected:
                        _ = unexpected^
                        raise MerError[Self.E].http(
                            HttpError.internal_server_error()
                        )
                    raise mer_err^
                _ = reason^
                raise MerError[Self.E].http(HttpError.internal_server_error())
        else:
            _ = exit^


@inline(.always)
def make_asgi_app[
    Cfg: MerConfigSpec,
    //,
    E: Movable & Deinitable = NoneType,
](cfg: Cfg) raises MerError[E] -> MerApp[Cfg, E]:
    """Create a compiled Pyramid `MerApp` from a committed `Configurator` (`config.make_asgi_app()`).
    """
    _ = cfg
    return MerApp[Cfg, E]()
