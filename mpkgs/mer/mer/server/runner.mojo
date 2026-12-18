"""Unified server execution engine (`serve_resolved_mer_app`) for `@mpkgs/mer` (`mer.server.runner`).

Handles both minimal 5-segment applications (`MER_EXT_NONE`) and arbitrarily extended
applications (up to 11 application segments plus optional executable-root `MerProcessAllocSeg`):
- Carves ONLY active segments via `carve_mer_segments[Cfg.ExtensionsMask](plan.segment_plan)`.
- Activates the optional consumer-funded Rust `ProgramAllocator` + AWS-LC native allocator
  when `plan.segment_plan.process_alloc_bytes > 0` before initializing any Rust bridge.
- Prepares ONLY enabled extensions under `comptime if` (disabled `MerServices` fields remain
  `NoneType` = 0 bytes) with zero duplicate Tokio thread pools.
- Packs `MerServices` into ONE `SharedSlot` in `MerControlSeg`, compiles Tier-1 Rust
  middleware strictly through `asgi.AsgiServerMiddlewareRegistry` in exact canonical
  layer order (`web_security -> otel -> identity [auto-derived from Cfg!] ->
  identity_endpoints` + `AsgiRouteTable`), serves at 0% idle CPU until OS signal, tears
  down in strict reverse order, and asserts `check_mer_zero_leaks == 0`.
"""

from std.builtin.rebind import rebind_var
from std.collections import Array, List
from std.collections.string import StringSpan
from std.ffi import c_size_t
from max.gpu.host import DeviceContext
from effect import (
    DiagnosticCapacity,
    DiagnosticOverflow,
    Diagnostics,
    Effect,
    EffectConstruction,
    Exit,
    LogLevel,
    Logger,
    MAXCPUProvider,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
    RunCancellation,
    SealedPlan,
    SharedSlot,
    Tracer,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.persistence import RateLimitPolicy
from asgi import (
    ASGI_AWS_LC_ERR_UNSUPPORTED_TARGET,
    ASGI_AWS_LC_OK,
    AsgiError,
    AsgiExtensions,
    AsgiLayerInstaller,
    AsgiMiddlewareLayer,
    AsgiRouteTable,
    AsgiServerMiddlewareRegistry,
    AsgiTokioRuntime,
    TokioSleepingClock,
    activate_rust_global_allocator,
    ffi_install_aws_lc_on_active_allocator,
    run_effect_exit,
    sql_aws_lc_allocator_usage,
)
from effect_tracing import RustTracingBackend
from effect_otel import (
    OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE,
    OTEL_SPAN_LEVEL_DEBUG,
    OTEL_SPAN_LEVEL_ERROR,
    OTEL_SPAN_LEVEL_INFO,
    OTEL_SPAN_LEVEL_TRACE,
    OTEL_SPAN_LEVEL_WARN,
    OtelAsgiHook,
    OtelBackend,
    OtelMetricRecorder,
    PreparedOwnedProviders,
)
from effect_sql import SharedTokioRuntime, SqlClient, SqlConnectOptions
from effect_server_identity import (
    IdentityAsgiHook,
    IdentityEndpointBudget,
    IdentityEndpointConfig,
    IdentityEndpointsMount,
    IdentityHandle,
    IdentityServiceConfig,
)
from effect_server_web import (
    CatalogLimits,
    CatalogRuntime,
    CultureSet,
    DashboardPolicy,
    FiniteOutputPolicy,
    MessageContract,
    PreparedAvailability,
    PrometheusHost,
    RawCatalogMessage,
    WebRuntimeHandle,
    WebSecurityConfig,
)
from ..app import (
    MerApp,
    MerRuntimeOptions,
    mer_asgi_policy_with_on_error,
    mer_on_memory_error,
)
from ..config import (
    MER_CACHE_SEG_MASK,
    MER_EXT_AVAILABILITY,
    MER_EXT_DASHBOARD,
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_ENDPOINTS,
    MER_EXT_IDENTITY_SQL,
    MER_EXT_LOCALE,
    MER_EXT_MAX_TASKS,
    MER_EXT_OTEL,
    MER_EXT_OUTPUT_CACHE,
    MER_EXT_PROMETHEUS,
    MER_EXT_RATE_LIMIT,
    MER_EXT_SQL,
    MER_EXT_TRACING,
    MER_EXT_WEB_SECURITY,
    MER_WEB_SEG_MASK,
    MerConfigSpec,
    MerEnv,
    MerSegments,
    MerServices,
    carve_mer_segments,
    check_mer_zero_leaks,
    collect_mer_segment_leaks,
    ext_active_segment_count,
    ext_has,
    ext_needs_cache_seg,
    ext_needs_identity_seg,
    ext_needs_otel_seg,
    ext_needs_sql_seg,
    ext_needs_tracing_seg,
    ext_needs_web_seg,
)
from ..dispatch import dispatch_bound_ws
from ..http import HttpError, MerError
from ..includes import (
    MerOtelDrainReport,
    drain_mer_otel_providers,
    install_mer_identity_endpoints,
    install_mer_identity_hook,
    install_mer_otel_hook_str,
    install_mer_web_security_hook,
    prepare_mer_dashboard,
    prepare_mer_identity,
    prepare_mer_identity_sql,
    prepare_mer_otel_providers_str,
    prepare_mer_output_cache,
    prepare_mer_prometheus_from_capacities,
    prepare_mer_rate_limiter_with_policy,
    prepare_mer_sql_with_shared_tokio,
    prepare_mer_tracing,
    prepare_mer_web_runtime,
    verify_mer_identity_zero_active_grants,
)
from ..limits import MerResolvedPlan
from ..routing import build_asgi_route_table
from ..security import build_identity_asgi_hook
from ..views import MerEnvHandler
from .hooks import (
    BoundAddress,
    MerAppInitContext,
    MerTeardownReport,
    _mer_env_commit_uncommitted_error,
    _use_mer_host,
    noop_init_app_state,
    noop_on_ready_with_env,
    noop_shutdown_effect,
    noop_startup_effect,
    noop_teardown_report,
)


# ---------------------------------------------------------------------------
# 1. Explicit Consumer Extension Configuration Records (Zero Hidden Defaults)
# ---------------------------------------------------------------------------


struct MerLocaleCatalogConfig(Copyable, Movable, UnsafeAuditedCapture):
    """Explicit consumer catalog configuration required when `MER_EXT_LOCALE` is enabled.
    """

    var cultures: CultureSet
    var limits: CatalogLimits
    var contracts: List[MessageContract]
    var raw_messages: List[RawCatalogMessage]
    var retained_versions: Int
    var reload_waiters: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var cultures: CultureSet,
        limits: CatalogLimits,
        var contracts: List[MessageContract],
        var raw_messages: List[RawCatalogMessage],
        retained_versions: Int,
        reload_waiters: Int,
    ):
        self.cultures = cultures^
        self.limits = limits
        self.contracts = contracts^
        self.raw_messages = raw_messages^
        self.retained_versions = retained_versions
        self.reload_waiters = reload_waiters

    def __init__(out self, *, copy: Self):
        self.cultures = copy.cultures.copy()
        self.limits = copy.limits
        self.contracts = copy.contracts.copy()
        self.raw_messages = copy.raw_messages.copy()
        self.retained_versions = copy.retained_versions
        self.reload_waiters = copy.reload_waiters


struct MerRateLimitConfig(Copyable, Movable, UnsafeAuditedCapture):
    """Explicit consumer rate-limit policy required when `MER_EXT_RATE_LIMIT` is enabled.
    """

    var max_buckets: Int
    var policy: RateLimitPolicy
    var namespace: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        max_buckets: Int,
        policy: RateLimitPolicy,
        var namespace: String,
    ):
        self.max_buckets = max_buckets
        self.policy = policy.copy()
        self.namespace = namespace^

    def __init__(out self, *, copy: Self):
        self.max_buckets = copy.max_buckets
        self.policy = copy.policy.copy()
        self.namespace = copy.namespace.copy()


struct MerServerExtensionOptions(Movable, UnsafeAuditedCapture):
    """Runtime extension options extracted from `ServerLimits` and fluent `MerServer` builders.
    """

    var tracing_recording: Bool
    var otel_service_name: String
    var otel_scope_name: String
    var otel_span_prefix: String
    var otel_emit_completion_logs: Bool
    var otel_flush_before_close: Bool
    var otel_fail_if_active_spans: Bool
    var sql_db_path: String
    var sql_mvcc: Bool
    var sql_acknowledge_native_turso_memory: Bool
    var sql_connect_options: Optional[SqlConnectOptions]
    var identity_config: Optional[IdentityServiceConfig]
    var identity_enable_cookie_auth: Bool
    var identity_enable_bearer_auth: Bool
    var identity_edge_authz: Bool
    var identity_endpoints_config: Optional[IdentityEndpointConfig]
    var identity_endpoints_budget: Optional[IdentityEndpointBudget]
    var web_metrics_bind: String
    var web_metrics_path: String
    var web_security_config: Optional[WebSecurityConfig]
    var output_cache_policy: Optional[FiniteOutputPolicy]
    var output_cache_retained_versions: Int
    var output_cache_write_waiters: Int
    var locale_config: Optional[MerLocaleCatalogConfig]
    var availability: Optional[PreparedAvailability]
    var rate_limit_config: Optional[MerRateLimitConfig]
    var dashboard_policy: Optional[DashboardPolicy]
    var dashboard_sample_interval_ms: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        tracing_recording: Bool = False,
        var otel_service_name: String = String(""),
        var otel_scope_name: String = String(""),
        var sql_db_path: String = String(""),
        sql_mvcc: Bool = False,
        var web_metrics_bind: String = String(""),
        var web_metrics_path: String = String(""),
    ):
        self.tracing_recording = tracing_recording
        self.otel_service_name = otel_service_name^
        self.otel_scope_name = otel_scope_name^
        self.otel_span_prefix = String("")
        self.otel_emit_completion_logs = True
        self.otel_flush_before_close = True
        self.otel_fail_if_active_spans = True
        self.sql_db_path = sql_db_path^
        self.sql_mvcc = sql_mvcc
        self.sql_acknowledge_native_turso_memory = False
        self.sql_connect_options = None
        self.identity_config = None
        self.identity_enable_cookie_auth = True
        self.identity_enable_bearer_auth = True
        self.identity_edge_authz = False
        self.identity_endpoints_config = None
        self.identity_endpoints_budget = None
        self.web_metrics_bind = web_metrics_bind^
        self.web_metrics_path = web_metrics_path^
        self.web_security_config = None
        self.output_cache_policy = None
        self.output_cache_retained_versions = 0
        self.output_cache_write_waiters = 0
        self.locale_config = None
        self.availability = None
        self.rate_limit_config = None
        self.dashboard_policy = None
        self.dashboard_sample_interval_ms = 0


# ---------------------------------------------------------------------------
# 2. Internal Deterministic Reverse-Order Teardown Holder & Helpers
# ---------------------------------------------------------------------------


def _otel_span_level_to_log_level(span_level: UInt8) -> LogLevel:
    if (
        span_level == OTEL_SPAN_LEVEL_TRACE
        or span_level == OTEL_SPAN_LEVEL_DEBUG
    ):
        return LogLevel.debug
    if span_level == OTEL_SPAN_LEVEL_WARN:
        return LogLevel.warn
    if span_level == OTEL_SPAN_LEVEL_ERROR:
        return LogLevel.error
    return LogLevel.info


def _activate_process_allocator[
    E: Movable & Deinitable
](
    proc_mem_opt: Optional[PreparedMemory],
    proc_ctrl_opt: Optional[PreparedMemory],
    process_alloc_bytes: Int,
    process_alloc_alignment: Int,
) raises MerError[E] -> StaticString:
    """Activate consumer-funded executable-root `ProgramAllocator` + AWS-LC native allocator.
    """
    guard case .some(ref proc_mem) = proc_mem_opt else:
        raise MerError[E].config(
            String("MerServer: missing carved MerProcessAllocSeg memory")
        )
    guard case .some(ref proc_ctrl) = proc_ctrl_opt else:
        raise MerError[E].config(
            String("MerServer: missing carved MerProcessAllocCtrlSeg memory")
        )
    var proc_alloc: RegionAllocator
    try:
        proc_alloc = RegionAllocator(proc_mem)
    except mem_err:
        raise MerError[E].from_memory(mem_err)
    try:
        activate_rust_global_allocator(
            proc_alloc,
            proc_ctrl,
            process_alloc_bytes,
            process_alloc_alignment,
        )
    except asgi_err:
        _ = proc_alloc^
        raise MerError[E].from_asgi(asgi_err)
    _ = proc_alloc^
    var aws_lc_st = ffi_install_aws_lc_on_active_allocator()
    if (
        aws_lc_st != ASGI_AWS_LC_OK
        and aws_lc_st != ASGI_AWS_LC_ERR_UNSUPPORTED_TARGET
    ):
        raise MerError[E].config(
            String(
                "MerServer: failed to install AWS-LC native allocator on active"
                " ProgramAllocator (status="
            )
            + String(Int(aws_lc_st))
            + ")"
        )
    return StaticString("ok") if aws_lc_st == ASGI_AWS_LC_OK else StaticString(
        "unsupported_target"
    )


def _prepare_max_cpu_contexts[W: Int]() raises -> Array[DeviceContext.CPU, W]:
    """Create `W` pairwise-distinct MAX CPU contexts without copying stream handles.
    """
    comptime assert W > 0, "TaskWidth must be strictly positive"
    var first = DeviceContext.CPU(api="cpu")
    var contexts = Array[DeviceContext.CPU, W](fill=first)
    for i in range(1, W):
        contexts[i] = DeviceContext.CPU(api="cpu")
    return contexts^


struct _MerRuntimeHolders[
    IdCaps: UInt32,
    IdPolicies: UInt32,
](Movable):
    """Stack-local teardown coordinator ensuring strict reverse-order release on both
    startup failure and normal server shutdown before `check_mer_zero_leaks`.
    """

    # Core memories & allocators
    var driver_mem: Optional[PreparedMemory]
    var cleanup_mem: Optional[PreparedMemory]
    var control_mem: Optional[PreparedMemory]
    var rust_alloc: Optional[RegionAllocator]
    var payload_alloc: Optional[RegionAllocator]

    # Extension allocators
    var tracing_alloc: Optional[RegionAllocator]
    var otel_alloc: Optional[RegionAllocator]
    var sql_alloc: Optional[RegionAllocator]
    var id_alloc: Optional[RegionAllocator]
    var web_alloc: Optional[RegionAllocator]
    var cache_alloc: Optional[RegionAllocator]

    # Native runtime & bridge handles (retained for ordered flush/close/verify)
    var asgi_rt: Optional[AsgiTokioRuntime]
    var shared_tokio: Optional[SharedTokioRuntime]
    var tracing_backend: Optional[RustTracingBackend]
    var otel_providers: Optional[PreparedOwnedProviders]
    var otel_backend: Optional[OtelBackend]
    var otel_recorder: Optional[OtelMetricRecorder]
    var otel_hook: Optional[OtelAsgiHook]
    var sql_client: Optional[SqlClient]
    var identity_handle: Optional[IdentityHandle[Self.IdCaps, Self.IdPolicies]]
    var id_endpoints_mount: Optional[IdentityEndpointsMount]
    var web_rt: Optional[WebRuntimeHandle]
    var prom_host: Optional[PrometheusHost]

    def __init__(out self):
        self.driver_mem = None
        self.cleanup_mem = None
        self.control_mem = None
        self.rust_alloc = None
        self.payload_alloc = None
        self.tracing_alloc = None
        self.otel_alloc = None
        self.sql_alloc = None
        self.id_alloc = None
        self.web_alloc = None
        self.cache_alloc = None
        self.asgi_rt = None
        self.shared_tokio = None
        self.tracing_backend = None
        self.otel_providers = None
        self.otel_backend = None
        self.otel_recorder = None
        self.otel_hook = None
        self.sql_client = None
        self.identity_handle = None
        self.id_endpoints_mount = None
        self.web_rt = None
        self.prom_host = None

    def release_all(
        deinit self,
        flush_otel: Bool,
        fail_if_active_spans: Bool,
        verify_identity_grants: Bool,
    ) -> Tuple[Optional[String], Optional[MerOtelDrainReport]]:
        """Release every initialized runtime handle and allocator in exact reverse order.

        Returns the first teardown error message (if any) and optional `MerOtelDrainReport`
        after STILL completing every remaining handle release so regional segments never
        outlive active background tasks.
        """
        var teardown_err: Optional[String] = None
        var otel_report: Optional[MerOtelDrainReport] = None

        # 1. Unmount D19 identity endpoints before draining sibling handles
        if self.id_endpoints_mount:
            var mount = self.id_endpoints_mount.take()
            _ = mount^

        # 2. Stop isolated loopback Prometheus host
        if self.prom_host:
            var prom = self.prom_host.take()
            prom.stop()
            _ = prom^

        # 3. Drain OTel providers (`force_flush` + `Logs -> Traces -> Metrics`), then drop handles
        if self.otel_providers:
            var providers = self.otel_providers.take()
            try:
                otel_report = drain_mer_otel_providers(
                    providers,
                    flush_before_close=flush_otel,
                    fail_if_active_spans=fail_if_active_spans,
                )
            except otel_err:
                if not teardown_err:
                    teardown_err = String(
                        "OTel provider teardown failed: "
                    ) + String(otel_err)
            if self.otel_hook:
                var hook = self.otel_hook.take()
                _ = hook^
            if self.otel_recorder:
                var rec = self.otel_recorder.take()
                _ = rec^
            if self.otel_backend:
                var bk = self.otel_backend.take()
                _ = bk^
            _ = providers^
        else:
            if self.otel_hook:
                var hook = self.otel_hook.take()
                _ = hook^
            if self.otel_recorder:
                var rec = self.otel_recorder.take()
                _ = rec^
            if self.otel_backend:
                var bk = self.otel_backend.take()
                _ = bk^

        # 4. Verify 0 active Identity grants and drop IdentityHandle
        if self.identity_handle:
            var id_h = self.identity_handle.take()
            if verify_identity_grants:
                try:
                    verify_mer_identity_zero_active_grants[
                        Self.IdCaps, Self.IdPolicies
                    ](id_h)
                except id_err:
                    if not teardown_err:
                        teardown_err = String(
                            "Identity teardown detected active grants: "
                        ) + String(id_err)
            _ = id_h^

        # 5. Close SQL connection pool cleanly and drop SqlClient
        if self.sql_client:
            var sc = self.sql_client.take()
            sc.close()
            _ = sc^

        # 6. Drop remaining runtime handles in exact reverse initialization order
        if self.web_rt:
            var wrt = self.web_rt.take()
            _ = wrt^
        if self.tracing_backend:
            var tb = self.tracing_backend.take()
            _ = tb^
        if self.shared_tokio:
            var st = self.shared_tokio.take()
            _ = st^
        if self.asgi_rt:
            var art = self.asgi_rt.take()
            _ = art^

        # 7. Drop all local RegionAllocator and PreparedMemory clones before zero-leak check
        if self.cache_alloc:
            var ca = self.cache_alloc.take()
            _ = ca^
        if self.web_alloc:
            var wa = self.web_alloc.take()
            _ = wa^
        if self.id_alloc:
            var ia = self.id_alloc.take()
            _ = ia^
        if self.sql_alloc:
            var sa = self.sql_alloc.take()
            _ = sa^
        if self.otel_alloc:
            var oa = self.otel_alloc.take()
            _ = oa^
        if self.tracing_alloc:
            var ta = self.tracing_alloc.take()
            _ = ta^
        if self.payload_alloc:
            var pa = self.payload_alloc.take()
            _ = pa^
        if self.rust_alloc:
            var ra = self.rust_alloc.take()
            _ = ra^
        if self.control_mem:
            var cm = self.control_mem.take()
            _ = cm^
        if self.cleanup_mem:
            var clm = self.cleanup_mem.take()
            _ = clm^
        if self.driver_mem:
            var dm = self.driver_mem.take()
            _ = dm^

        return (teardown_err^, otel_report^)


# ---------------------------------------------------------------------------
# 2b. Canonical Tier-1 Rust Middleware Installers (`AsgiServerMiddlewareRegistry`)
# ---------------------------------------------------------------------------


struct _MerWebSecurityInstaller[
    o_rt: ImmOrigin,
    o_cfg: ImmOrigin,
](AsgiLayerInstaller):
    comptime LAYER = AsgiMiddlewareLayer.web_security
    comptime OUTPUT = NoneType

    var web_rt: Pointer[WebRuntimeHandle, Self.o_rt]
    var config: Pointer[WebSecurityConfig, Self.o_cfg]
    var response_header_buffers: Int
    var response_header_bytes: Int
    var ensure_otel_fallback: Bool

    def __init__(
        out self,
        ref[Self.o_rt] web_rt: WebRuntimeHandle,
        ref[Self.o_cfg] config: WebSecurityConfig,
        response_header_buffers: Int,
        response_header_bytes: Int,
        ensure_otel_fallback: Bool,
    ):
        self.web_rt = Pointer(to=web_rt)
        self.config = Pointer(to=config)
        self.response_header_buffers = response_header_buffers
        self.response_header_bytes = response_header_bytes
        self.ensure_otel_fallback = ensure_otel_fallback

    def install(self, extensions: AsgiExtensions) raises AsgiError -> NoneType:
        try:
            _ = install_mer_web_security_hook(
                self.web_rt[],
                extensions,
                self.config[],
                response_header_buffers=self.response_header_buffers,
                response_header_bytes=self.response_header_bytes,
                ensure_otel_fallback=self.ensure_otel_fallback,
            )
        except wb_err:
            _ = wb_err
            raise AsgiError.config()
        return NoneType()


struct _MerOtelInstaller[
    o_prov: ImmOrigin,
    o_pref: ImmOrigin,
](AsgiLayerInstaller):
    comptime LAYER = AsgiMiddlewareLayer.otel
    comptime OUTPUT = OtelAsgiHook

    var providers: Pointer[PreparedOwnedProviders, Self.o_prov]
    var span_prefix: Pointer[String, Self.o_pref]
    var emit_completion_logs: Bool

    def __init__(
        out self,
        ref[Self.o_prov] providers: PreparedOwnedProviders,
        ref[Self.o_pref] span_prefix: String,
        emit_completion_logs: Bool,
    ):
        self.providers = Pointer(to=providers)
        self.span_prefix = Pointer(to=span_prefix)
        self.emit_completion_logs = emit_completion_logs

    def install(
        self, extensions: AsgiExtensions
    ) raises AsgiError -> OtelAsgiHook:
        try:
            return install_mer_otel_hook_str(
                extensions,
                self.providers[],
                StringSpan(self.span_prefix[]),
                self.emit_completion_logs,
            )
        except ot_err:
            _ = ot_err
            raise AsgiError.config()


struct _MerIdentityInstaller[
    Caps: UInt32,
    Policies: UInt32,
    o_id: ImmOrigin,
    o_hook: ImmOrigin,
](AsgiLayerInstaller):
    comptime LAYER = AsgiMiddlewareLayer.identity
    comptime OUTPUT = NoneType

    var identity: Pointer[IdentityHandle[Self.Caps, Self.Policies], Self.o_id]
    var hook: Pointer[IdentityAsgiHook, Self.o_hook]

    def __init__(
        out self,
        ref[Self.o_id] identity: IdentityHandle[Self.Caps, Self.Policies],
        ref[Self.o_hook] hook: IdentityAsgiHook,
    ):
        self.identity = Pointer(to=identity)
        self.hook = Pointer(to=hook)

    def install(self, extensions: AsgiExtensions) raises AsgiError -> NoneType:
        try:
            install_mer_identity_hook[Self.Caps, Self.Policies](
                self.identity[], extensions, self.hook[]
            )
        except id_err:
            _ = id_err
            raise AsgiError.config()
        return NoneType()


struct _MerIdentityEndpointsInstaller[
    Caps: UInt32,
    Policies: UInt32,
    o_id: ImmOrigin,
    o_alloc: ImmOrigin,
    o_ctrl: ImmOrigin,
    o_cfg: ImmOrigin,
    o_bud: ImmOrigin,
](AsgiLayerInstaller):
    comptime LAYER = AsgiMiddlewareLayer.identity_endpoints
    comptime OUTPUT = IdentityEndpointsMount

    var identity: Pointer[IdentityHandle[Self.Caps, Self.Policies], Self.o_id]
    var id_alloc: Pointer[RegionAllocator, Self.o_alloc]
    var control_mem: Pointer[PreparedMemory, Self.o_ctrl]
    var config: Pointer[IdentityEndpointConfig, Self.o_cfg]
    var budget: Pointer[IdentityEndpointBudget, Self.o_bud]

    def __init__(
        out self,
        ref[Self.o_id] identity: IdentityHandle[Self.Caps, Self.Policies],
        ref[Self.o_alloc] id_alloc: RegionAllocator,
        ref[Self.o_ctrl] control_mem: PreparedMemory,
        ref[Self.o_cfg] config: IdentityEndpointConfig,
        ref[Self.o_bud] budget: IdentityEndpointBudget,
    ):
        self.identity = Pointer(to=identity)
        self.id_alloc = Pointer(to=id_alloc)
        self.control_mem = Pointer(to=control_mem)
        self.config = Pointer(to=config)
        self.budget = Pointer(to=budget)

    def install(
        self, extensions: AsgiExtensions
    ) raises AsgiError -> IdentityEndpointsMount:
        try:
            return install_mer_identity_endpoints[Self.Caps, Self.Policies](
                self.identity[],
                self.id_alloc[],
                self.control_mem[],
                extensions,
                self.config[],
                self.budget[],
            )
        except ep_err:
            _ = ep_err
            raise AsgiError.config()


# ---------------------------------------------------------------------------
# 3. Inner Lifetime-Scoped Preparation & Execution Helper
# ---------------------------------------------------------------------------


def _prepare_and_serve_with_holders[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    HttpHandler: MerEnvHandler[
        E,
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ],
    MaxHeaders: Int,
    OnReady: def(BoundAddress) thin -> None,
    OnStartup: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> None,
    OnShutdown: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> None,
    EnableProgramAllocator: Bool = False,
    InitAppState: def(
        MerAppInitContext[Cfg.ExtensionsMask]
    ) thin raises MerError[E] -> Cfg.AppStateType = noop_init_app_state[
        Cfg.ExtensionsMask, E, Cfg.AppStateType
    ],
    OnStartupEffect: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> Effect[
        NoneType,
        MerError[E],
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ] = noop_startup_effect[
        E,
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ],
    OnShutdownEffect: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> Effect[
        NoneType,
        MerError[E],
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ] = noop_shutdown_effect[
        E,
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ],
    OnReadyWithEnv: def(
        BoundAddress,
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ) thin -> None = noop_on_ready_with_env[
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ],
](
    segs: MerSegments[Cfg.ExtensionsMask],
    mut res: _MerRuntimeHolders[Cfg.IdentityCapsMask, Cfg.IdentityPoliciesMask],
    bind_address: String,
    root_path: String,
    var app: MerApp[Cfg, E],
    plan: MerResolvedPlan,
    ext_opts: MerServerExtensionOptions,
    enable_asgi_fallback: Bool,
    fast_sync_addr: c_size_t = c_size_t(0),
) raises MerError[E] -> Exit[NoneType, MerError[E]]:
    """Initialize core + enabled extension handles into `res`, serve until shutdown, and return `Exit`.

    All transient handles (`MerServices` staging fields, `MerEnv`, `AsgiExtensions`, `MerApp`,
    `EffectConstruction`) are scoped strictly inside this frame so Mojo guarantees their full
    destruction BEFORE the caller invokes `res^.release_all(...)` and `check_mer_zero_leaks`.
    """
    comptime Ext = Cfg.ExtensionsMask
    comptime IdCaps = Cfg.IdentityCapsMask
    comptime IdPolicies = Cfg.IdentityPoliciesMask
    comptime TaskWidth = Cfg.TaskWidthValue
    comptime AppState = Cfg.AppStateType
    comptime EnvType = MerEnv[Ext, IdCaps, IdPolicies, TaskWidth, AppState]
    comptime SvcType = MerServices[Ext, IdCaps, IdPolicies, TaskWidth, AppState]
    comptime NeedsSharedTokio = (
        ext_needs_sql_seg(Ext)
        or ext_needs_identity_seg(Ext)
        or ext_has(Ext, MER_EXT_PROMETHEUS)
    )

    # 1. Clone core memories & allocators directly into `res`.
    try:
        res.driver_mem = segs.asgi_driver_mem.try_clone()
        res.cleanup_mem = segs.asgi_cleanup_mem.try_clone()
        res.control_mem = segs.control_mem.try_clone()
        res.rust_alloc = RegionAllocator(segs.asgi_rust_mem)
        res.payload_alloc = RegionAllocator(segs.asgi_payload_mem)
    except mem_err:
        raise MerError[E].from_memory(mem_err)

    # 2. Prepare core `AsgiTokioRuntime` & `TokioSleepingClock`.
    try:
        var art = AsgiTokioRuntime.prepare(
            res.rust_alloc.value(),
            res.driver_mem.value(),
            plan.asgi_rust_budget,
            plan.tokio_config,
        )
        res.asgi_rt = art^
    except asgi_err:
        raise MerError[E].from_asgi(asgi_err)

    var clk: TokioSleepingClock
    try:
        clk = TokioSleepingClock(res.asgi_rt.value().try_clone())
    except mem_err:
        raise MerError[E].from_memory(mem_err)

    # 3. Attach shared Tokio handle once (zero duplicate Tokio pools).
    comptime if NeedsSharedTokio:
        try:
            var st = SharedTokioRuntime.from_owned_raw(
                res.asgi_rt.value().shared_tokio_handle(),
                res.control_mem.value(),
            )
            res.shared_tokio = st^
        except sql_err:
            raise MerError[E].config(
                String("MerServer: failed to attach SharedTokioRuntime: ")
                + String(sql_err)
            )

    # 4. Conditionally prepare ONLY enabled extensions (`NoneType` = 0 bytes when disabled).
    var tracing_alloc_field: SvcType.TracingAllocField
    var tracing_backend_field: SvcType.TracingBackendField
    comptime if (Ext & MER_EXT_TRACING) != 0:
        guard case .some(ref tr_cap) = plan.tracing_cap else:
            raise MerError[E].config(
                String("MerServer: missing resolved TracingCapacity")
            )
        guard case .some(ref tr_budget) = plan.tracing_budget else:
            raise MerError[E].config(
                String("MerServer: missing resolved TracingSegmentBudget")
            )
        try:
            var ta = RegionAllocator(segs.tracing_memory())
            var tb = prepare_mer_tracing(
                ta,
                res.control_mem.value(),
                tr_budget,
                tr_cap,
                ext_opts.tracing_recording,
            )
            tracing_alloc_field = rebind_var[SvcType.TracingAllocField](
                ta.try_clone()
            )
            tracing_backend_field = rebind_var[SvcType.TracingBackendField](
                tb.try_clone()
            )
            res.tracing_alloc = ta^
            res.tracing_backend = tb^
        except tr_err:
            raise MerError[E].config(
                String("MerServer: failed to prepare tracing: ")
                + String(tr_err)
            )
    else:
        tracing_alloc_field = rebind_var[SvcType.TracingAllocField](NoneType())
        tracing_backend_field = rebind_var[SvcType.TracingBackendField](
            NoneType()
        )

    var otel_alloc_field: SvcType.OtelAllocField
    var otel_backend_field: SvcType.OtelBackendField
    var tracer_svc_field: SvcType.TracerSvcField
    var logger_svc_field: SvcType.LoggerSvcField
    var otel_recorder_field: SvcType.OtelRecorderField
    comptime if (Ext & MER_EXT_OTEL) != 0:
        guard case .some(ref ot_cap) = plan.otel_cap else:
            raise MerError[E].config(
                String("MerServer: missing resolved OtelCapacity")
            )
        guard case .some(ref ot_limits) = plan.otel_limits else:
            raise MerError[E].config(
                String("MerServer: missing resolved OtelExportLimits")
            )
        guard case .some(ref ot_budget) = plan.otel_budget else:
            raise MerError[E].config(
                String("MerServer: missing resolved OtelSegmentBudget")
            )
        try:
            var oa = RegionAllocator(segs.otel_memory())
            var providers = prepare_mer_otel_providers_str(
                oa,
                res.control_mem.value(),
                ot_budget,
                ot_cap,
                ot_limits,
                StringSpan(ext_opts.otel_scope_name),
                StringSpan(ext_opts.otel_service_name),
            )
            var backend = OtelBackend.from_providers(providers)
            var recorder = backend.metric_recorder()
            var diag_cap = DiagnosticCapacity.bounded(ot_cap.diagnostic_entries)
            var diag = Diagnostics(
                diag_cap,
                DiagnosticOverflow.discard_oldest,
                res.control_mem.value(),
                res.driver_mem.value(),
            )
            var min_level = _otel_span_level_to_log_level(ot_limits.span_level)
            var tracer_svc = backend.tracer(
                diag.try_clone(), res.control_mem.value()
            )
            var logger_svc = backend.logger(
                min_level, diag^, res.control_mem.value()
            )
            otel_alloc_field = rebind_var[SvcType.OtelAllocField](
                oa.try_clone()
            )
            otel_backend_field = rebind_var[SvcType.OtelBackendField](
                backend.try_clone()
            )
            tracer_svc_field = rebind_var[SvcType.TracerSvcField](tracer_svc^)
            logger_svc_field = rebind_var[SvcType.LoggerSvcField](logger_svc^)
            otel_recorder_field = rebind_var[SvcType.OtelRecorderField](
                recorder.try_clone()
            )
            res.otel_alloc = oa^
            res.otel_providers = providers^
            res.otel_backend = backend^
            res.otel_recorder = recorder^
        except ot_err:
            raise MerError[E].config(
                String("MerServer: failed to prepare OpenTelemetry: ")
                + String(ot_err)
            )
    else:
        otel_alloc_field = rebind_var[SvcType.OtelAllocField](NoneType())
        otel_backend_field = rebind_var[SvcType.OtelBackendField](NoneType())
        tracer_svc_field = rebind_var[SvcType.TracerSvcField](NoneType())
        logger_svc_field = rebind_var[SvcType.LoggerSvcField](NoneType())
        otel_recorder_field = rebind_var[SvcType.OtelRecorderField](NoneType())

    var sql_alloc_field: SvcType.SqlAllocField
    var shared_tokio_field: SvcType.SharedTokioField
    var sql_client_field: SvcType.SqlClientField
    comptime if (Ext & MER_EXT_SQL) != 0:
        guard case .some(ref sq_cap) = plan.sql_cap else:
            raise MerError[E].config(
                String("MerServer: missing resolved SqlCapacities")
            )
        guard case .some(ref sq_budget) = plan.sql_budget else:
            raise MerError[E].config(
                String("MerServer: missing resolved SqlSegmentBudget")
            )
        var connect_opts: SqlConnectOptions
        if case .some(ref custom_opts) = ext_opts.sql_connect_options:
            connect_opts = custom_opts.copy()
        else:
            connect_opts = SqlConnectOptions(
                url_or_path=ext_opts.sql_db_path.copy(),
                statement_cache_capacity=sq_cap.prepared_statements,
                busy_timeout_ms=plan.host_capacities.drain_timeout_ms,
                foreign_keys=True,
                create_if_missing=True,
                read_only=False,
                experimental_fts=False,
                acknowledge_native_turso_memory=ext_opts.sql_acknowledge_native_turso_memory,
                in_memory=(ext_opts.sql_db_path == ":memory:"),
                sync_remote_url=String(""),
                sync_auth_token=String(""),
                mvcc=ext_opts.sql_mvcc,
            )
        try:
            var sa = RegionAllocator(segs.sql_memory())
            var sc = prepare_mer_sql_with_shared_tokio(
                res.shared_tokio.value(),
                sa,
                res.control_mem.value(),
                sq_budget,
                sq_cap,
                connect_opts,
            )
            sql_alloc_field = rebind_var[SvcType.SqlAllocField](sa.try_clone())
            shared_tokio_field = rebind_var[SvcType.SharedTokioField](
                res.shared_tokio.value().try_clone()
            )
            sql_client_field = rebind_var[SvcType.SqlClientField](
                sc.try_clone()
            )
            res.sql_alloc = sa^
            res.sql_client = sc^
        except sql_err:
            raise MerError[E].config(
                String("MerServer: failed to prepare SQL client: ")
                + String(sql_err)
            )
    else:
        sql_alloc_field = rebind_var[SvcType.SqlAllocField](NoneType())
        shared_tokio_field = rebind_var[SvcType.SharedTokioField](NoneType())
        sql_client_field = rebind_var[SvcType.SqlClientField](NoneType())

    var identity_alloc_field: SvcType.IdentityAllocField
    var identity_handle_field: SvcType.IdentityHandleField
    comptime if (Ext & MER_EXT_IDENTITY) != 0:
        guard case .some(ref id_cap) = plan.identity_cap else:
            raise MerError[E].config(
                String("MerServer: missing resolved IdentityCapacity")
            )
        guard case .some(ref id_budget) = plan.identity_budget else:
            raise MerError[E].config(
                String("MerServer: missing resolved IdentitySegmentBudget")
            )
        guard case .some(ref id_cfg) = ext_opts.identity_config else:
            raise MerError[E].config(
                String(
                    "MerServer: MER_EXT_IDENTITY requires explicit"
                    " IdentityServiceConfig via"
                    " MerServer.with_identity_config(...)"
                )
            )
        try:
            var ia = RegionAllocator(segs.identity_memory())
            var id_handle: IdentityHandle[IdCaps, IdPolicies]
            comptime if ext_has(Ext, MER_EXT_IDENTITY_SQL):
                id_handle = prepare_mer_identity_sql[IdCaps, IdPolicies](
                    res.sql_client.value(),
                    ia,
                    res.control_mem.value(),
                    res.shared_tokio.value(),
                    id_cap,
                    id_budget,
                    id_cfg,
                )
            else:
                id_handle = prepare_mer_identity[IdCaps, IdPolicies](
                    ia,
                    res.control_mem.value(),
                    res.shared_tokio.value(),
                    id_cap,
                    id_budget,
                    id_cfg,
                )
            identity_alloc_field = rebind_var[SvcType.IdentityAllocField](
                ia.try_clone()
            )
            identity_handle_field = rebind_var[SvcType.IdentityHandleField](
                id_handle.try_clone()
            )
            res.id_alloc = ia^
            res.identity_handle = id_handle^
        except id_err:
            raise MerError[E].config(
                String("MerServer: failed to prepare identity service: ")
                + String(id_err)
            )
    else:
        identity_alloc_field = rebind_var[SvcType.IdentityAllocField](
            NoneType()
        )
        identity_handle_field = rebind_var[SvcType.IdentityHandleField](
            NoneType()
        )

    var web_rt_field: SvcType.WebRtField
    var prom_host_field: SvcType.PromHostField
    comptime if (Ext & MER_WEB_SEG_MASK) != 0:
        guard case .some(ref wb_cap) = plan.web_cap else:
            raise MerError[E].config(
                String("MerServer: missing resolved WebCapacities")
            )
        guard case .some(ref wb_budget) = plan.web_budget else:
            raise MerError[E].config(
                String("MerServer: missing resolved WebSegmentBudget")
            )
        try:
            var wa = RegionAllocator(segs.web_memory())
            var wrt = prepare_mer_web_runtime(
                wa, res.control_mem.value(), wb_cap, wb_budget
            )
            comptime if ext_has(Ext, MER_EXT_WEB_SECURITY):
                web_rt_field = rebind_var[SvcType.WebRtField](wrt.try_clone())
            else:
                web_rt_field = rebind_var[SvcType.WebRtField](NoneType())
            res.web_alloc = wa^
            res.web_rt = wrt^
        except wb_err:
            raise MerError[E].config(
                String("MerServer: failed to prepare web runtime: ")
                + String(wb_err)
            )

        comptime if ext_has(Ext, MER_EXT_PROMETHEUS):
            if len(ext_opts.web_metrics_bind.as_bytes()) == 0:
                raise MerError[E].config(
                    String(
                        "MerServer: MER_EXT_PROMETHEUS requires non-empty"
                        " WebSecurityLimits.metrics_bind"
                    )
                )
            try:
                var prom = prepare_mer_prometheus_from_capacities(
                    res.web_rt.value(),
                    res.shared_tokio.value(),
                    res.control_mem.value(),
                    ext_opts.web_metrics_bind.copy(),
                    ext_opts.web_metrics_path.copy(),
                    wb_cap,
                )
                prom_host_field = rebind_var[SvcType.PromHostField](
                    prom.try_clone()
                )
                res.prom_host = prom^
            except prom_err:
                raise MerError[E].config(
                    String("MerServer: failed to start PrometheusHost: ")
                    + String(prom_err)
                )
        else:
            prom_host_field = rebind_var[SvcType.PromHostField](NoneType())
    else:
        web_rt_field = rebind_var[SvcType.WebRtField](NoneType())
        prom_host_field = rebind_var[SvcType.PromHostField](NoneType())

    var cache_alloc_field: SvcType.CacheAllocField
    var output_cache_field: SvcType.OutputCacheField
    var catalog_field: SvcType.CatalogField
    var availability_field: SvcType.AvailabilityField
    var rate_limiter_field: SvcType.RateLimiterField
    var tracker_field: SvcType.TrackerField
    var sampler_field: SvcType.SamplerField
    var dashboard_field: SvcType.DashboardField
    comptime if (Ext & MER_CACHE_SEG_MASK) != 0:
        var cache_mem: PreparedMemory
        try:
            cache_mem = segs.cache_memory().try_clone()
            var ca = RegionAllocator(cache_mem)
            cache_alloc_field = rebind_var[SvcType.CacheAllocField](
                ca.try_clone()
            )
            res.cache_alloc = ca^
        except mem_err:
            raise MerError[E].from_memory(mem_err)

        comptime if ext_has(Ext, MER_EXT_OUTPUT_CACHE):
            guard case .some(ref oc_policy) = ext_opts.output_cache_policy else:
                raise MerError[E].config(
                    String(
                        "MerServer: MER_EXT_OUTPUT_CACHE requires explicit"
                        " FiniteOutputPolicy via"
                        " MerServer.with_output_cache(...)"
                    )
                )
            try:
                var oc = prepare_mer_output_cache(
                    cache_mem,
                    res.cache_alloc.value(),
                    oc_policy.copy(),
                    ext_opts.output_cache_retained_versions,
                    ext_opts.output_cache_write_waiters,
                )
                output_cache_field = rebind_var[SvcType.OutputCacheField](oc^)
            except wb_err:
                raise MerError[E].from_web(wb_err)
        else:
            output_cache_field = rebind_var[SvcType.OutputCacheField](
                NoneType()
            )

        comptime if ext_has(Ext, MER_EXT_LOCALE):
            guard case .some(ref loc_cfg) = ext_opts.locale_config else:
                raise MerError[E].config(
                    String(
                        "MerServer: MER_EXT_LOCALE requires explicit catalog"
                        " configuration via MerServer.with_locale_catalog(...)"
                    )
                )
            try:
                var cat = CatalogRuntime.create(
                    cache_mem,
                    loc_cfg.cultures.copy(),
                    loc_cfg.limits,
                    loc_cfg.contracts.copy(),
                    loc_cfg.raw_messages,
                    loc_cfg.retained_versions,
                    loc_cfg.reload_waiters,
                )
                catalog_field = rebind_var[SvcType.CatalogField](cat^)
            except wb_err:
                raise MerError[E].from_web(wb_err)
        else:
            catalog_field = rebind_var[SvcType.CatalogField](NoneType())

        comptime if ext_has(Ext, MER_EXT_AVAILABILITY):
            guard case .some(ref av) = ext_opts.availability else:
                raise MerError[E].config(
                    String(
                        "MerServer: MER_EXT_AVAILABILITY requires explicit"
                        " PreparedAvailability via"
                        " MerServer.with_availability(...)"
                    )
                )
            availability_field = rebind_var[SvcType.AvailabilityField](
                av.copy()
            )
        else:
            availability_field = rebind_var[SvcType.AvailabilityField](
                NoneType()
            )

        comptime if ext_has(Ext, MER_EXT_RATE_LIMIT):
            guard case .some(ref rl_cfg) = ext_opts.rate_limit_config else:
                raise MerError[E].config(
                    String(
                        "MerServer: MER_EXT_RATE_LIMIT requires explicit"
                        " MerRateLimitConfig via MerServer.with_rate_limit(...)"
                    )
                )
            try:
                var rl = prepare_mer_rate_limiter_with_policy(
                    cache_mem,
                    rl_cfg.max_buckets,
                    rl_cfg.policy,
                    StringSpan(rl_cfg.namespace),
                )
                rate_limiter_field = rebind_var[SvcType.RateLimiterField](rl^)
            except wb_err:
                raise MerError[E].from_web(wb_err)
        else:
            rate_limiter_field = rebind_var[SvcType.RateLimiterField](
                NoneType()
            )

        comptime if ext_has(Ext, MER_EXT_DASHBOARD):
            guard case .some(ref dash_pol) = ext_opts.dashboard_policy else:
                raise MerError[E].config(
                    String(
                        "MerServer: MER_EXT_DASHBOARD requires explicit"
                        " DashboardPolicy via"
                        " MerServer.with_dashboard_policy(...)"
                    )
                )
            if ext_opts.dashboard_sample_interval_ms <= 0:
                raise MerError[E].config(
                    String(
                        "MerServer: MER_EXT_DASHBOARD requires positive"
                        " sample_interval_ms via"
                        " MerServer.with_dashboard_policy(...)"
                    )
                )
            guard case .some(ref wrt) = res.web_rt else:
                raise MerError[E].config(
                    String(
                        "MerServer: MER_EXT_DASHBOARD requires a"
                        " WebRuntimeHandle (enable mer_web_security or"
                        " mer_prometheus alongside mer_dashboard)"
                    )
                )
            try:
                var dash_rt = prepare_mer_dashboard(
                    wrt,
                    cache_mem,
                    dash_pol.copy(),
                    ext_opts.dashboard_sample_interval_ms,
                )
                var trk, smp, dash = dash_rt^.into_parts()
                tracker_field = rebind_var[SvcType.TrackerField](trk^)
                sampler_field = rebind_var[SvcType.SamplerField](smp^)
                dashboard_field = rebind_var[SvcType.DashboardField](dash^)
            except wb_err:
                raise MerError[E].from_web(wb_err)
        else:
            tracker_field = rebind_var[SvcType.TrackerField](NoneType())
            sampler_field = rebind_var[SvcType.SamplerField](NoneType())
            dashboard_field = rebind_var[SvcType.DashboardField](NoneType())

        _ = cache_mem^
    else:
        cache_alloc_field = rebind_var[SvcType.CacheAllocField](NoneType())
        output_cache_field = rebind_var[SvcType.OutputCacheField](NoneType())
        catalog_field = rebind_var[SvcType.CatalogField](NoneType())
        availability_field = rebind_var[SvcType.AvailabilityField](NoneType())
        rate_limiter_field = rebind_var[SvcType.RateLimiterField](NoneType())
        tracker_field = rebind_var[SvcType.TrackerField](NoneType())
        sampler_field = rebind_var[SvcType.SamplerField](NoneType())
        dashboard_field = rebind_var[SvcType.DashboardField](NoneType())

    var tasks_field: SvcType.TasksField
    comptime if ext_has(Ext, MER_EXT_MAX_TASKS):
        try:
            var cpu_contexts = _prepare_max_cpu_contexts[TaskWidth]()
            var provider = MAXCPUProvider[TaskWidth](
                cpu_contexts^, res.control_mem.value()
            )
            tasks_field = rebind_var[SvcType.TasksField](provider^)
        except task_err:
            raise MerError[E].config(
                String("MerServer: failed to prepare MAXCPUProvider: ")
                + String(task_err)
            )
    else:
        tasks_field = rebind_var[SvcType.TasksField](NoneType())

    # 4b. Initialize optional consumer `AppState` inside consumer-owned regional memory.
    var init_cache_alloc: Optional[RegionAllocator] = None
    comptime if ext_needs_cache_seg(Ext):
        try:
            init_cache_alloc = res.cache_alloc.value().try_clone()
        except mem_err:
            raise MerError[E].from_memory(mem_err)
    var init_web_rt: Optional[WebRuntimeHandle] = None
    comptime if ext_needs_web_seg(Ext):
        try:
            init_web_rt = res.web_rt.value().try_clone()
        except mem_err:
            raise MerError[E].from_memory(mem_err)
    var init_otel_console = False
    comptime if ext_needs_otel_seg(Ext):
        if case .some(ref ot_lim) = plan.otel_limits:
            init_otel_console = (
                ot_lim.provider_mode == OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE
            )
    var init_ctx: MerAppInitContext[Ext]
    try:
        init_ctx = MerAppInitContext[Ext](
            control_mem=res.control_mem.value().try_clone(),
            driver_mem=res.driver_mem.value().try_clone(),
            payload_alloc=res.payload_alloc.value().try_clone(),
            cache_alloc=init_cache_alloc^,
            web_rt=init_web_rt^,
            max_render_bytes=plan.max_render_bytes,
            max_problem_bytes=plan.max_problem_bytes,
            root_memory_bytes=plan.segment_plan.total_root_bytes,
            otel_console=init_otel_console,
        )
    except mem_err:
        raise MerError[E].from_memory(mem_err)
    var app_state_field = InitAppState(init_ctx)
    _ = init_ctx^

    # 5. Pack `MerServices` into ONE `SharedSlot` in `MerControlSeg` and build `MerEnv`.
    var svc_slot: SharedSlot[SvcType]
    var root_cancel: RunCancellation
    var registry: AsgiServerMiddlewareRegistry
    try:
        var services = SvcType(
            res.driver_mem.value().try_clone(),
            res.cleanup_mem.value().try_clone(),
            res.control_mem.value().try_clone(),
            res.rust_alloc.value().try_clone(),
            res.payload_alloc.value().try_clone(),
            res.asgi_rt.value().try_clone(),
            clk^,
            tracing_alloc_field^,
            tracing_backend_field^,
            otel_alloc_field^,
            otel_backend_field^,
            tracer_svc_field^,
            logger_svc_field^,
            otel_recorder_field^,
            sql_alloc_field^,
            shared_tokio_field^,
            sql_client_field^,
            identity_alloc_field^,
            identity_handle_field^,
            web_rt_field^,
            prom_host_field^,
            cache_alloc_field^,
            output_cache_field^,
            catalog_field^,
            availability_field^,
            rate_limiter_field^,
            tracker_field^,
            sampler_field^,
            dashboard_field^,
            tasks_field^,
            app_state_field^,
            max_render_bytes=plan.max_render_bytes,
            max_problem_bytes=plan.max_problem_bytes,
        )
        svc_slot = EnvType.share_services(services^, res.control_mem.value())
        root_cancel = RunCancellation.prepare(res.driver_mem.value())
        registry = AsgiServerMiddlewareRegistry.create(
            res.driver_mem.value(),
            enable_asgi_fallback=enable_asgi_fallback,
        )
    except mem_err:
        raise MerError[E].from_memory(mem_err)

    var env = EnvType(svc_slot^, root_cancel^, None)

    # 6. Compile Tier-1 Rust middleware strictly through `AsgiServerMiddlewareRegistry`
    #    in exact canonical order: `web_security -> otel -> identity -> identity_endpoints`,
    #    plus the authoritative Axum `AsgiRouteTable` derived from `Cfg`.
    var route_table = build_asgi_route_table[Cfg, E](
        res.driver_mem.value(),
        enable_asgi_fallback=enable_asgi_fallback,
    )
    var mounted_table: Optional[AsgiRouteTable]
    try:
        mounted_table = route_table.try_clone()
    except mem_err:
        _ = route_table^
        raise MerError[E].from_memory(mem_err)
    try:
        registry.set_route_table(route_table^)
    except asgi_err:
        raise MerError[E].from_asgi(asgi_err)

    # Layer 1: `web_security` (`configure_app`, `before_routing_checked`, `after_response`)
    comptime if ext_has(Ext, MER_EXT_WEB_SECURITY):
        if case .some(ref ws_cfg) = ext_opts.web_security_config:
            try:
                _ = registry.register(
                    _MerWebSecurityInstaller(
                        res.web_rt.value(),
                        ws_cfg,
                        response_header_buffers=Int(
                            plan.host_capacities.max_concurrent_requests
                        ),
                        response_header_bytes=Int(
                            plan.host_capacities.max_response_header_bytes
                        ),
                        ensure_otel_fallback=(not ext_needs_otel_seg(Ext)),
                    )
                )
            except asgi_err:
                raise MerError[E].from_asgi(asgi_err)

    # Layer 2: `otel` (`around_selection`, `on_exit`)
    comptime if ext_needs_otel_seg(Ext):
        var span_prefix = (
            ext_opts.otel_span_prefix.copy() if len(
                ext_opts.otel_span_prefix.as_bytes()
            )
            > 0 else ext_opts.otel_scope_name.copy()
        )
        try:
            var ot_hook = registry.register(
                _MerOtelInstaller(
                    res.otel_providers.value(),
                    span_prefix,
                    ext_opts.otel_emit_completion_logs,
                )
            )
            res.otel_hook = ot_hook^
        except asgi_err:
            raise MerError[E].config(
                String("MerServer: failed to install OTel ASGI hook: ")
                + String(asgi_err)
            )

    # Layer 3 & 4: `identity` (auto-derived from `Cfg`!) -> `identity_endpoints`
    comptime if ext_needs_identity_seg(Ext):
        var id_hook_cfg = build_identity_asgi_hook[Cfg](
            enable_cookie_auth=ext_opts.identity_enable_cookie_auth,
            enable_bearer_auth=ext_opts.identity_enable_bearer_auth,
            edge_authz=ext_opts.identity_edge_authz,
        )
        try:
            _ = registry.register(
                _MerIdentityInstaller[IdCaps, IdPolicies](
                    res.identity_handle.value(), id_hook_cfg
                )
            )
        except asgi_err:
            raise MerError[E].config(
                String("MerServer: failed to install Identity ASGI hook: ")
                + String(asgi_err)
            )
        comptime if ext_has(Ext, MER_EXT_IDENTITY_ENDPOINTS):
            if case .some(ref ep_cfg) = ext_opts.identity_endpoints_config:
                if case .some(ref ep_budget) = (
                    ext_opts.identity_endpoints_budget
                ):
                    try:
                        var ep_mount = registry.register(
                            _MerIdentityEndpointsInstaller[IdCaps, IdPolicies](
                                res.identity_handle.value(),
                                res.id_alloc.value(),
                                res.control_mem.value(),
                                ep_cfg,
                                ep_budget,
                            )
                        )
                        res.id_endpoints_mount = ep_mount^
                    except asgi_err:
                        raise MerError[E].config(
                            String(
                                "MerServer: failed to mount Identity endpoints:"
                                " "
                            )
                            + String(asgi_err)
                        )

    var exts: AsgiExtensions
    try:
        exts = registry^.into_extensions()
    except asgi_err:
        raise MerError[E].from_asgi(asgi_err)

    # 7. Build inert `AsgiServer`, drop `MerApp` before serving, and run until OS signal.
    var eff_c: EffectConstruction[MerError[E], EnvType]
    try:
        eff_c = EffectConstruction[MerError[E], EnvType](
            res.driver_mem.value().try_clone(), mer_on_memory_error[E]
        )
    except mem_err:
        raise MerError[E].from_memory(mem_err)

    var options = MerRuntimeOptions(
        bind_address=bind_address.copy(),
        root_path=root_path.copy(),
        host_capacities=plan.host_capacities,
        host_policy=plan.host_policy,
        tokio_config=plan.tokio_config,
        rust_budget=plan.asgi_rust_budget,
        segment_plan=plan.segment_plan,
    )
    var policy = mer_asgi_policy_with_on_error[E, EnvType](
        plan.host_policy,
        _mer_env_commit_uncommitted_error[
            E, Ext, IdCaps, IdPolicies, TaskWidth, MaxHeaders, AppState
        ],
    )
    var asgi_server = app.build_server_with_policy[
        EnvType,
        HttpHandler,
        MaxHeaders,
        dispatch_bound_ws[Cfg, E, EnvType],
        OnStartup,
        OnShutdown,
    ](
        options,
        policy,
        eff_c,
        Optional(exts^),
        max_render_bytes=plan.max_render_bytes,
        max_problem_bytes=plan.max_problem_bytes,
        fast_sync_addr=fast_sync_addr,
        mounted_table=mounted_table^,
    )
    _ = app^

    var prog = asgi_server^.with_host[
        NoneType,
        _use_mer_host[
            E,
            EnvType,
            OnReady,
            OnStartupEffect,
            OnShutdownEffect,
            OnReadyWithEnv,
        ],
        mer_on_memory_error[E],
    ](eff_c)
    var exit = run_effect_exit(prog^, env^)
    _ = eff_c^
    return exit^


# ---------------------------------------------------------------------------
# 4. Unified Public Entrypoint (`serve_resolved_mer_app`)
# ---------------------------------------------------------------------------


def serve_resolved_mer_app[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    HttpHandler: MerEnvHandler[
        E,
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ],
    MaxHeaders: Int,
    OnReady: def(BoundAddress) thin -> None,
    OnStartup: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> None,
    OnShutdown: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> None,
    EnableProgramAllocator: Bool = False,
    InitAppState: def(
        MerAppInitContext[Cfg.ExtensionsMask]
    ) thin raises MerError[E] -> Cfg.AppStateType = noop_init_app_state[
        Cfg.ExtensionsMask, E, Cfg.AppStateType
    ],
    OnStartupEffect: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> Effect[
        NoneType,
        MerError[E],
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ] = noop_startup_effect[
        E,
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ],
    OnShutdownEffect: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> Effect[
        NoneType,
        MerError[E],
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ] = noop_shutdown_effect[
        E,
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ],
    OnTeardownReport: def(
        MerTeardownReport
    ) thin -> None = noop_teardown_report,
    OnReadyWithEnv: def(
        BoundAddress,
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ) thin -> None = noop_on_ready_with_env[
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ],
](
    bind_address: String,
    root_path: String,
    var app: MerApp[Cfg, E],
    plan: MerResolvedPlan,
    ext_opts: MerServerExtensionOptions,
    enable_asgi_fallback: Bool = True,
    fast_sync_addr: c_size_t = c_size_t(0),
) raises MerError[E]:
    """Carve active segments, prepare enabled extensions, serve until OS signal, and assert 0 leaks.
    """
    comptime assert MaxHeaders > 0, "MaxHeaders must be > 0"
    comptime Ext = Cfg.ExtensionsMask
    comptime IdCaps = Cfg.IdentityCapsMask
    comptime IdPolicies = Cfg.IdentityPoliciesMask

    if plan.max_response_headers > MaxHeaders:
        _ = app^
        raise MerError[E].config(
            String(
                "MerServer: plan.max_response_headers exceeds compile-time"
                " MaxHeaders"
            )
        )
    if plan.max_render_bytes <= 0 or plan.max_problem_bytes <= 0:
        _ = app^
        raise MerError[E].config(
            String(
                "MerServer: MerResolvedPlan requires positive max_render_bytes"
                " and max_problem_bytes"
            )
        )

    # 1. Carve ONLY active segments from ONE root `MemoryPlan`.
    var segs: MerSegments[Ext]
    var sealed: SealedPlan
    try:
        segs, sealed = carve_mer_segments[Ext](plan.segment_plan)
    except budget_err:
        _ = app^
        raise MerError[E].from_budget(budget_err)

    # 2. Optional executable-root Rust `ProgramAllocator` + AWS-LC native allocator
    #    (`comptime`-gated so apps without `process_alloc_pct > 0` emit zero references to
    #    `asgi-rust-program-allocator` symbols).
    var aws_lc_status: StaticString = StaticString("disabled")
    var program_allocator_enabled = False
    comptime if EnableProgramAllocator:
        if plan.segment_plan.process_alloc_bytes > 0:
            try:
                aws_lc_status = _activate_process_allocator[E](
                    segs.process_alloc_mem,
                    segs.process_alloc_ctrl_mem,
                    plan.segment_plan.process_alloc_bytes,
                    plan.segment_plan.process_alloc_alignment,
                )
                program_allocator_enabled = True
            except alloc_err:
                _ = app^
                _ = segs^
                _ = sealed^
                raise alloc_err^
    else:
        if plan.segment_plan.process_alloc_bytes > 0:
            _ = app^
            _ = segs^
            _ = sealed^
            raise MerError[E].config(
                String(
                    "MerServer: plan.segment_plan.process_alloc_bytes > 0"
                    " requires EnableProgramAllocator=True"
                )
            )

    # 3. Prepare & serve inside inner frame; guarantee full reverse-order release on both paths.
    var res = _MerRuntimeHolders[IdCaps, IdPolicies]()
    var exit: Exit[NoneType, MerError[E]]
    try:
        exit = _prepare_and_serve_with_holders[
            Cfg,
            E,
            HttpHandler,
            MaxHeaders,
            OnReady,
            OnStartup,
            OnShutdown,
            EnableProgramAllocator,
            InitAppState,
            OnStartupEffect,
            OnShutdownEffect,
            OnReadyWithEnv,
        ](
            segs,
            res,
            bind_address,
            root_path,
            app^,
            plan,
            ext_opts,
            enable_asgi_fallback,
            fast_sync_addr,
        )
    except run_err:
        var _td_err, _td_otel = res^.release_all(False, False, False)
        _ = _td_err^
        _ = _td_otel^
        _ = segs^
        _ = sealed^
        raise run_err^

    # 4. Strict reverse-order teardown & 0-leak verification across every active segment.
    var teardown_err, otel_report = res^.release_all(
        flush_otel=ext_opts.otel_flush_before_close,
        fail_if_active_spans=ext_opts.otel_fail_if_active_spans,
        verify_identity_grants=True,
    )
    var leaked = check_mer_zero_leaks[Ext](segs)
    var segment_leaks = collect_mer_segment_leaks[Ext](segs)

    var allocation_calls = UInt64(0)
    var refused_calls = UInt64(0)
    var deallocation_calls = UInt64(0)
    var live_payload_bytes = UInt64(0)
    var high_water_payload_bytes = UInt64(0)
    var bootstrap_reserved_bytes = UInt64(0)
    var process_reserved_bytes = UInt64(0)
    var native_aws_lc_allocation_calls = UInt64(0)
    var alloc_usage_err: Optional[MerError[E]] = None

    comptime if EnableProgramAllocator:
        if program_allocator_enabled:
            try:
                var usage = sql_aws_lc_allocator_usage()
                allocation_calls = UInt64(usage.allocation_calls)
                refused_calls = UInt64(usage.refused_calls)
                deallocation_calls = UInt64(usage.deallocation_calls)
                live_payload_bytes = UInt64(usage.live_payload_bytes)
                high_water_payload_bytes = UInt64(
                    usage.high_water_payload_bytes
                )
                bootstrap_reserved_bytes = UInt64(
                    usage.bootstrap_reserved_bytes
                )
                process_reserved_bytes = UInt64(usage.process_reserved_bytes)
                native_aws_lc_allocation_calls = UInt64(
                    usage.native_aws_lc_allocation_calls
                )
            except asgi_err:
                alloc_usage_err = MerError[E].from_asgi(asgi_err)

    var report = MerTeardownReport(
        active_segments=ext_active_segment_count(Ext),
        leaked_bytes=leaked,
        program_allocator_enabled=program_allocator_enabled,
        allocation_calls=allocation_calls,
        refused_calls=refused_calls,
        deallocation_calls=deallocation_calls,
        live_payload_bytes=live_payload_bytes,
        high_water_payload_bytes=high_water_payload_bytes,
        bootstrap_reserved_bytes=bootstrap_reserved_bytes,
        process_reserved_bytes=process_reserved_bytes,
        native_aws_lc_allocation_calls=native_aws_lc_allocation_calls,
        aws_lc_status=aws_lc_status,
        otel_report=otel_report^,
        segment_leaks=segment_leaks^,
    )
    OnTeardownReport(report)

    _ = segs^
    _ = sealed^

    if case .some(ref td_msg) = teardown_err:
        _ = exit^
        raise MerError[E].config(td_msg.copy())

    if leaked != 0:
        _ = exit^
        raise MerError[E].config(
            String("MerServer teardown detected regional memory leak (")
            + String(leaked)
            + " active bytes)"
        )

    if alloc_usage_err:
        _ = exit^
        raise alloc_usage_err.take()

    if program_allocator_enabled and refused_calls != UInt64(0):
        _ = exit^
        raise MerError[E].config(
            String(
                "MerServer: executable-root ProgramAllocator recorded refused"
                " calls ("
            )
            + String(refused_calls)
            + ")"
        )

    if not exit.is_success():
        try:
            _ = exit^.take()
        except reason:
            if reason.is_interrupted():
                _ = reason^
                return
            if reason.is_expected():
                var mer_err: MerError[E]
                try:
                    mer_err = reason^.take_expected()
                except unexpected:
                    _ = unexpected^
                    raise MerError[E].http(HttpError.internal_server_error())
                raise mer_err^
            _ = reason^
            raise MerError[E].http(HttpError.internal_server_error())
    else:
        _ = exit^
