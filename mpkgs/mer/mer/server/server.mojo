"""User-facing `MerServer` and `make_server` for `@mpkgs/mer` (`mer.server.server`).

Provides:
- `MerServer[Cfg, E, MaxHeaders, OnReady, OnStartup, OnShutdown, ConfigureExtensions]`
  carrying the resolved `MerResolvedPlan`, compiled `MerApp`, bind address, root path, and
  optional runtime extension configurations with zero magic numbers or silent clamps.
- `MerServer.serve_forever(var self)` serving the full `comptime`-monomorphized Pyramid
  pipeline (`dispatch_configured_pipeline`) + WebSocket dispatch until OS signal, with strict
  reverse-order teardown and `check_mer_zero_leaks == 0`.
- `MerServer.serve_forever_with_handler[HttpHandler](var self)` running a custom root HTTP
  handler while delegating 100% of segment budgeting, carving, extension initialization,
  serving, and 0-leak teardown to `MerServer`.
- `make_server[...](host, port, app^, limits^, ...)` strictly validating host/port/header
  bounds, calling `limits.resolve_plan()`, and returning a ready-to-serve `MerServer`.
"""

from std.collections import List
from std.ffi import c_size_t
from effect import Effect
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.persistence import RateLimitPolicy
from asgi import AsgiExtensions, AsgiScope, CAsgiQuickReply
from asgi.driver import make_fast_sync_addr
from effect_sql import SqlConnectOptions
from effect_server_identity import (
    IdentityAsgiHook,
    IdentityEndpointBudget,
    IdentityEndpointConfig,
    IdentityServiceConfig,
)
from effect_server_web import (
    CatalogLimits,
    CultureSet,
    DashboardPolicy,
    FiniteOutputPolicy,
    MessageContract,
    PreparedAvailability,
    RawCatalogMessage,
    WebSecurityConfig,
)
from ..app import MerApp
from ..config import (
    MER_EXT_OTEL,
    MER_EXT_SQL,
    MER_EXT_TRACING,
    MER_WEB_SEG_MASK,
    MerConfigSpec,
    MerEnv,
)
from ..dispatch import dispatch_configured_pipeline
from ..http import MerError
from ..limits import MerResolvedPlan, ServerLimits
from ..views import MerHandler
from .hooks import (
    BoundAddress,
    MerAppInitContext,
    MerTeardownReport,
    _touch_init_app_state,
    noop_configure_extensions,
    noop_init_app_state,
    noop_lifespan_hook,
    noop_on_ready,
    noop_on_ready_with_env,
    noop_shutdown_effect,
    noop_startup_effect,
    noop_teardown_report,
)
from .runner import (
    MerLocaleCatalogConfig,
    MerRateLimitConfig,
    MerServerExtensionOptions,
    serve_resolved_mer_app,
)


# ---------------------------------------------------------------------------
# Authoritative RFC 9293 / IANA 16-Bit TCP Port Constants
# ---------------------------------------------------------------------------

# Port 0 requests an OS-assigned ephemeral port (`bind(2)` / RFC 9293).
comptime _TCP_PORT_MIN: Int = 0
# Maximum 16-bit unsigned TCP port (`2^16 - 1`, RFC 9293 / IANA).
comptime _TCP_PORT_MAX: Int = 65535


def _format_bind_address(host: String, port: Int) -> String:
    """Format `host` + `port` as `host:port` (bracketing bare IPv6 literals per RFC 3986).
    """
    var bytes = host.as_bytes()
    var has_colon = False
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord(":")):
            has_colon = True
            break
    if has_colon and len(bytes) > 0 and bytes[0] != UInt8(ord("[")):
        return String("[") + host + "]:" + String(port)
    return host + ":" + String(port)


# ---------------------------------------------------------------------------
# 1. Ready-to-Serve `MerServer[Cfg, ...]`
# ---------------------------------------------------------------------------


struct MerServer[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable = NoneType,
    MaxHeaders: Int = 64,
    OnReady: def(BoundAddress) thin -> None = noop_on_ready,
    OnStartup: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> None = noop_lifespan_hook[
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ],
    OnShutdown: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> None = noop_lifespan_hook[
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ],
    ConfigureExtensions: def(
        mut AsgiExtensions,
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ) thin raises -> None = noop_configure_extensions[
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ],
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
](Movable, UnsafeAuditedCapture):
    """Ready-to-serve `@mpkgs/mer` ASGI 3.0 server holding a resolved `MerResolvedPlan`.

    Carves ONLY active segments, initializes ONLY enabled extensions, serves at 0% idle CPU
    until OS signal (`SIGTERM`/`SIGINT`), tears down in strict reverse order, and asserts
    `check_mer_zero_leaks == 0`.
    """

    comptime Env = MerEnv[
        Self.Cfg.ExtensionsMask,
        Self.Cfg.IdentityCapsMask,
        Self.Cfg.IdentityPoliciesMask,
        Self.Cfg.TaskWidthValue,
        Self.Cfg.AppStateType,
    ]

    var bind_address: String
    var root_path: String
    var app: MerApp[Self.Cfg, Self.E]
    var plan: MerResolvedPlan
    var tracing_recording: Bool
    var otel_service_name: String
    var otel_scope_name: String
    var sql_db_path: String
    var web_metrics_bind: String
    var web_metrics_path: String
    var enable_asgi_fallback: Bool

    # Optional extension-specific runtime configurations (supplied via fluent `with_*` builders)
    var _otel_span_prefix: String
    var _otel_emit_completion_logs: Bool
    var _otel_flush_before_close: Bool
    var _otel_fail_if_active_spans: Bool
    var _sql_acknowledge_native_turso_memory: Bool
    var _sql_connect_options: Optional[SqlConnectOptions]
    var _identity_config: Optional[IdentityServiceConfig]
    var _identity_hook: Optional[IdentityAsgiHook]
    var _identity_endpoints_config: Optional[IdentityEndpointConfig]
    var _identity_endpoints_budget: Optional[IdentityEndpointBudget]
    var _web_security_config: Optional[WebSecurityConfig]
    var _output_cache_policy: Optional[FiniteOutputPolicy]
    var _output_cache_retained_versions: Int
    var _output_cache_write_waiters: Int
    var _locale_config: Optional[MerLocaleCatalogConfig]
    var _availability: Optional[PreparedAvailability]
    var _rate_limit_config: Optional[MerRateLimitConfig]
    var _dashboard_policy: Optional[DashboardPolicy]
    var _dashboard_sample_interval_ms: Int
    var _fast_sync_addr: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Cfg.AppStateType]()
        MerApp[Self.Cfg, Self.E].audit_capture()
        MerResolvedPlan.audit_capture()

    def __init__(
        out self,
        var bind_address: String,
        var root_path: String,
        var app: MerApp[Self.Cfg, Self.E],
        var plan: MerResolvedPlan,
        tracing_recording: Bool = False,
        var otel_service_name: String = String(""),
        var otel_scope_name: String = String(""),
        var sql_db_path: String = String(""),
        var web_metrics_bind: String = String(""),
        var web_metrics_path: String = String(""),
        enable_asgi_fallback: Bool = True,
    ):
        comptime assert Self.MaxHeaders > 0, "MerServer MaxHeaders must be > 0"
        _touch_init_app_state[
            Self.Cfg.ExtensionsMask, Self.E, Self.Cfg.AppStateType
        ](Self.InitAppState)
        self.bind_address = bind_address^
        self.root_path = root_path^
        self.app = app^
        self.plan = plan^
        self.tracing_recording = tracing_recording
        self.otel_service_name = otel_service_name^
        self.otel_scope_name = otel_scope_name^
        self.sql_db_path = sql_db_path^
        self.web_metrics_bind = web_metrics_bind^
        self.web_metrics_path = web_metrics_path^
        self.enable_asgi_fallback = enable_asgi_fallback
        self._otel_span_prefix = String("")
        self._otel_emit_completion_logs = True
        self._otel_flush_before_close = True
        self._otel_fail_if_active_spans = True
        self._sql_acknowledge_native_turso_memory = False
        self._sql_connect_options = None
        self._identity_config = None
        self._identity_hook = None
        self._identity_endpoints_config = None
        self._identity_endpoints_budget = None
        self._web_security_config = None
        self._output_cache_policy = None
        self._output_cache_retained_versions = 0
        self._output_cache_write_waiters = 0
        self._locale_config = None
        self._availability = None
        self._rate_limit_config = None
        self._dashboard_policy = None
        self._dashboard_sample_interval_ms = 0
        self._fast_sync_addr = c_size_t(0)

    # -----------------------------------------------------------------------
    # Fluent Extension Runtime Builders (Zero Hidden Defaults / Zero Clamps)
    # -----------------------------------------------------------------------

    def with_otel_hook(
        var self,
        var span_prefix: String = String(""),
        emit_completion_logs: Bool = True,
    ) -> Self:
        """Customize the OTel ASGI hook span prefix and completion-log behavior.
        """
        self._otel_span_prefix = span_prefix^
        self._otel_emit_completion_logs = emit_completion_logs
        return self^

    def with_otel_teardown(
        var self,
        flush_before_close: Bool = True,
        fail_if_active_spans: Bool = True,
    ) -> Self:
        """Configure OTel provider flush and active-span verification during shutdown.
        """
        self._otel_flush_before_close = flush_before_close
        self._otel_fail_if_active_spans = fail_if_active_spans
        return self^

    def with_native_turso_memory_acknowledged(
        var self, acknowledged: Bool = True
    ) -> Self:
        """Explicitly acknowledge Turso native memory outside regional SQL pools (`MER_EXT_SQL`).
        """
        self._sql_acknowledge_native_turso_memory = acknowledged
        return self^

    def with_sql_options(var self, var options: SqlConnectOptions) -> Self:
        """Supply explicit `effect_sql.SqlConnectOptions` for `MER_EXT_SQL`."""
        self._sql_connect_options = options^
        return self^

    def with_identity_config(
        var self, var config: IdentityServiceConfig
    ) -> Self:
        """Supply explicit `IdentityServiceConfig` (keyring, origin, cookies) for `MER_EXT_IDENTITY`.
        """
        self._identity_config = config^
        return self^

    def with_identity_hook(var self, var hook: IdentityAsgiHook) -> Self:
        """Attach Layer-1 `IdentityAsgiHook` (`EXT_IDENTITY_GRANT`) onto `AsgiExtensions`.
        """
        self._identity_hook = hook^
        return self^

    def with_identity_endpoints(
        var self,
        var config: IdentityEndpointConfig,
        var budget: IdentityEndpointBudget,
    ) -> Self:
        """Attach Phase 0B D19 `IdentityEndpoints` mount config & budget (`MER_EXT_IDENTITY_ENDPOINTS`).
        """
        self._identity_endpoints_config = config^
        self._identity_endpoints_budget = budget^
        return self^

    def with_web_security_config(
        var self, var config: WebSecurityConfig
    ) -> Self:
        """Attach Layer-1 `WebSecurityConfig` (CSP, HSTS, CORS, Forwarding, Nonce) for `MER_EXT_WEB_SECURITY`.
        """
        self._web_security_config = config^
        return self^

    def with_output_cache(
        var self,
        var policy: FiniteOutputPolicy,
        retained_versions: Int,
        write_waiters: Int,
    ) -> Self:
        """Supply explicit `FiniteOutputPolicy` and snapshot/writer bounds for `MER_EXT_OUTPUT_CACHE`.
        """
        self._output_cache_policy = policy^
        self._output_cache_retained_versions = retained_versions
        self._output_cache_write_waiters = write_waiters
        return self^

    def with_locale_catalog(
        var self,
        var cultures: CultureSet,
        limits: CatalogLimits,
        var contracts: List[MessageContract],
        var raw_messages: List[RawCatalogMessage],
        retained_versions: Int,
        reload_waiters: Int,
    ) -> Self:
        """Supply explicit `CatalogRuntime` configuration for `MER_EXT_LOCALE`.
        """
        self._locale_config = MerLocaleCatalogConfig(
            cultures^,
            limits,
            contracts^,
            raw_messages^,
            retained_versions,
            reload_waiters,
        )
        return self^

    def with_availability(
        var self, var availability: PreparedAvailability
    ) -> Self:
        """Supply explicit `PreparedAvailability` evaluator for `MER_EXT_AVAILABILITY`.
        """
        self._availability = availability^
        return self^

    def with_rate_limit(
        var self,
        max_buckets: Int,
        policy: RateLimitPolicy,
        var namespace: String,
    ) -> Self:
        """Supply explicit `RateLimitPolicy` and bucket ceiling for `MER_EXT_RATE_LIMIT`.
        """
        self._rate_limit_config = MerRateLimitConfig(
            max_buckets, policy, namespace^
        )
        return self^

    def with_dashboard_policy(
        var self,
        var policy: DashboardPolicy,
        sample_interval_ms: Int,
    ) -> Self:
        """Supply explicit `DashboardPolicy` and sampling interval (ms) for `MER_EXT_DASHBOARD`.
        """
        self._dashboard_policy = policy^
        self._dashboard_sample_interval_ms = sample_interval_ms
        return self^

    def with_fast_sync[
        fast_sync_fn: def(
            AsgiScope, Self.Env.SharedServices, mut CAsgiQuickReply
        ) thin -> Int32
    ](var self) -> Self:
        """Attach a comptime-monomorphized Tier-1 1-FFI synchronous fast-path handler.

        Requests returning `ASGI_DONE_QUICK_REPLY` settle in 1 FFI crossing; returning
        `ASGI_PENDING` falls through cleanly to the compiled Pyramid `Effect` pipeline.
        """
        self._fast_sync_addr = make_fast_sync_addr[
            MerError[Self.E], Self.Env, fast_sync_fn
        ]()
        return self^

    # -----------------------------------------------------------------------
    # Serving Entrypoints (`serve_forever` & `serve_forever_with_handler`)
    # -----------------------------------------------------------------------

    def serve_forever(deinit self) raises MerError[Self.E]:
        """Serve the compiled Pyramid pipeline until OS signal, then drain and verify 0 leaks.
        """
        (
            self
            ^.serve_forever_with_handler[
                dispatch_configured_pipeline[Self.Cfg, Self.E, Self.Env, 0, 0]
            ]()
        )

    def serve_forever_with_handler[
        HttpHandler: MerHandler[Self.E, Self.Env]
    ](deinit self) raises MerError[Self.E]:
        """Serve a custom root `HttpHandler` using this server's resolved plan, extensions, and 0-leak teardown.
        """
        var enable_fallback = self.enable_asgi_fallback
        var ext_opts = MerServerExtensionOptions(
            tracing_recording=self.tracing_recording,
            otel_service_name=self.otel_service_name^,
            otel_scope_name=self.otel_scope_name^,
            sql_db_path=self.sql_db_path^,
            web_metrics_bind=self.web_metrics_bind^,
            web_metrics_path=self.web_metrics_path^,
        )
        ext_opts.otel_span_prefix = self._otel_span_prefix^
        ext_opts.otel_emit_completion_logs = self._otel_emit_completion_logs
        ext_opts.otel_flush_before_close = self._otel_flush_before_close
        ext_opts.otel_fail_if_active_spans = self._otel_fail_if_active_spans
        ext_opts.sql_acknowledge_native_turso_memory = (
            self._sql_acknowledge_native_turso_memory
        )
        ext_opts.sql_connect_options = self._sql_connect_options^
        ext_opts.identity_config = self._identity_config^
        ext_opts.identity_hook = self._identity_hook^
        ext_opts.identity_endpoints_config = self._identity_endpoints_config^
        ext_opts.identity_endpoints_budget = self._identity_endpoints_budget^
        ext_opts.web_security_config = self._web_security_config^
        ext_opts.output_cache_policy = self._output_cache_policy^
        ext_opts.output_cache_retained_versions = (
            self._output_cache_retained_versions
        )
        ext_opts.output_cache_write_waiters = self._output_cache_write_waiters
        ext_opts.locale_config = self._locale_config^
        ext_opts.availability = self._availability^
        ext_opts.rate_limit_config = self._rate_limit_config^
        ext_opts.dashboard_policy = self._dashboard_policy^
        ext_opts.dashboard_sample_interval_ms = (
            self._dashboard_sample_interval_ms
        )

        var bind_addr = self.bind_address^
        var root_path = self.root_path^
        var app = self.app^
        var plan = self.plan^
        var fast_sync_addr = self._fast_sync_addr

        serve_resolved_mer_app[
            Self.Cfg,
            Self.E,
            HttpHandler,
            Self.MaxHeaders,
            Self.OnReady,
            Self.OnStartup,
            Self.OnShutdown,
            Self.ConfigureExtensions,
            Self.EnableProgramAllocator,
            Self.InitAppState,
            Self.OnStartupEffect,
            Self.OnShutdownEffect,
            Self.OnTeardownReport,
            Self.OnReadyWithEnv,
        ](
            bind_addr,
            root_path,
            app^,
            plan,
            ext_opts,
            enable_asgi_fallback=enable_fallback,
            fast_sync_addr=fast_sync_addr,
        )


# ---------------------------------------------------------------------------
# 2. Pyramid-Style `make_server(...)` Entrypoint
# ---------------------------------------------------------------------------


def make_server[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    memory: Int,
    server_pct: Int,
    app_pct: Int,
    driver_pct: Int,
    payload_pct: Int,
    cleanup_pct: Int,
    control_pct: Int,
    tracing_pct: Int,
    otel_pct: Int,
    sql_pct: Int,
    identity_pct: Int,
    web_pct: Int,
    cache_pct: Int,
    process_alloc_pct: Int,
    root_alignment: Int,
    //,
    MaxHeaders: Int = 64,
    OnReady: def(BoundAddress) thin -> None = noop_on_ready,
    OnStartup: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> None = noop_lifespan_hook[
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ],
    OnShutdown: def(
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ) thin -> None = noop_lifespan_hook[
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ],
    ConfigureExtensions: def(
        mut AsgiExtensions,
        mut MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ],
    ) thin raises -> None = noop_configure_extensions[
        MerEnv[
            Cfg.ExtensionsMask,
            Cfg.IdentityCapsMask,
            Cfg.IdentityPoliciesMask,
            Cfg.TaskWidthValue,
            Cfg.AppStateType,
        ]
    ],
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
    host: String,
    port: Int,
    var app: MerApp[Cfg, E],
    var limits: ServerLimits[
        Cfg,
        memory,
        server_pct,
        app_pct,
        driver_pct,
        payload_pct,
        cleanup_pct,
        control_pct,
        tracing_pct,
        otel_pct,
        sql_pct,
        identity_pct,
        web_pct,
        cache_pct,
        process_alloc_pct,
        E,
        root_alignment,
    ],
    root_path: String = String(""),
    enable_asgi_fallback: Bool = True,
) raises MerError[E] -> MerServer[
    Cfg,
    E,
    MaxHeaders,
    OnReady,
    OnStartup,
    OnShutdown,
    ConfigureExtensions,
    process_alloc_pct > 0,
    InitAppState,
    OnStartupEffect,
    OnShutdownEffect,
    OnTeardownReport,
    OnReadyWithEnv,
]:
    """Validate host, port, and header bounds, resolve `limits.resolve_plan()`, and return `MerServer`.

    Performs zero silent clamps:
    - Rejects empty `host`.
    - Rejects `port` outside `0..=65535` (RFC 9293).
    - Rejects `limits.max_response_headers > MaxHeaders`.
    - Propagates any `MerBudgetError` from `limits.resolve_plan()` as `MerError[E].from_budget(...)`.
    """
    comptime assert MaxHeaders > 0, "make_server MaxHeaders must be > 0"
    _touch_init_app_state[Cfg.ExtensionsMask, E, Cfg.AppStateType](InitAppState)
    if len(host.as_bytes()) == 0:
        _ = app^
        _ = limits^
        raise MerError[E].config(String("make_server requires non-empty host"))
    if port < _TCP_PORT_MIN or port > _TCP_PORT_MAX:
        _ = app^
        _ = limits^
        raise MerError[E].config(
            String("make_server requires port in 0..=65535")
        )
    if limits.max_response_headers > MaxHeaders:
        _ = app^
        _ = limits^
        raise MerError[E].config(
            String(
                "make_server: limits.max_response_headers exceeds compile-time"
                " MaxHeaders"
            )
        )

    var plan: MerResolvedPlan
    try:
        plan = limits.resolve_plan[MaxHeaders]()
    except budget_err:
        _ = app^
        _ = limits^
        raise MerError[E].from_budget(budget_err)

    var tracing_recording = False
    comptime if (Cfg.ExtensionsMask & MER_EXT_TRACING) != 0:
        tracing_recording = limits.tracing_limits().recording

    var otel_service_name = String("")
    var otel_scope_name = String("")
    comptime if (Cfg.ExtensionsMask & MER_EXT_OTEL) != 0:
        otel_service_name = limits.otel_limits().service_name.copy()
        otel_scope_name = limits.otel_limits().scope_name.copy()

    var sql_db_path = String("")
    comptime if (Cfg.ExtensionsMask & MER_EXT_SQL) != 0:
        sql_db_path = limits.sql_limits().db_path.copy()

    var web_metrics_bind = String("")
    var web_metrics_path = String("")
    comptime if (Cfg.ExtensionsMask & MER_WEB_SEG_MASK) != 0:
        web_metrics_bind = limits.web_limits().metrics_bind.copy()
        web_metrics_path = limits.web_limits().metrics_path.copy()

    _ = limits^
    var bind_address = _format_bind_address(host, port)
    return MerServer[
        Cfg,
        E,
        MaxHeaders,
        OnReady,
        OnStartup,
        OnShutdown,
        ConfigureExtensions,
        process_alloc_pct > 0,
        InitAppState,
        OnStartupEffect,
        OnShutdownEffect,
        OnTeardownReport,
        OnReadyWithEnv,
    ](
        bind_address=bind_address^,
        root_path=root_path.copy(),
        app=app^,
        plan=plan^,
        tracing_recording=tracing_recording,
        otel_service_name=otel_service_name^,
        otel_scope_name=otel_scope_name^,
        sql_db_path=sql_db_path^,
        web_metrics_bind=web_metrics_bind^,
        web_metrics_path=web_metrics_path^,
        enable_asgi_fallback=enable_asgi_fallback,
    )
