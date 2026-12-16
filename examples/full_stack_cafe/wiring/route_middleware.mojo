"""Pyramid middleware, security policy, auto-dispatched static/i18n sources, live probes, and exception views."""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiScope, HasAsgiPayloadMemory, HasAsgiRequest
from effect_otel import (
    OTEL_SPAN_INTERNAL,
    Otel,
    OtelAttribute,
    OtelContext,
    OtelRequestContext,
    OtelSpanOptions,
)
from effect_server_web import (
    ADMISSION_MUTATION,
    ADMISSION_NEW_SESSION,
    ADMISSION_OPERATIONAL,
    ADMISSION_READ,
    EmbeddedViteAssets,
    I18nJsonPolicy,
    LiveProbe,
    PROBE_ROLE_READINESS,
    ViteAssetPolicy,
    WebError,
    maintenance_admit_effect,
    match_operational_path,
    sql_readiness_async_effect,
)
from mer import (
    ACLHelper,
    IdentitySecurityPolicy,
    MerAclAce,
    MerError,
    MerHandler,
    MerIdentity,
    MerLocaleBundleSource,
    MerPermissionResult,
    MerRequest,
    MerResponse,
    MerSecurityPolicy,
    MerStaticAssetSource,
    mer_on_asgi_error,
    mer_on_memory_error,
    serve_vite_effect,
)
from ..budget import CAFE_MAX_REQUEST_BODY_BYTES
from ..env import CafeEnv
from ..i18n import CAFE_LOCALE_BUNDLE
from ..routes import CAFE_ROUTES, CAFE_STATIC_PREFIX
from .errors import (
    CafeError,
    mer_http_err,
    on_mer_asgi_err,
    on_mer_cafe_mem,
    on_mer_maint_rejected,
    on_web_mem,
    unit_to_committed,
)
from .http import (
    build_cafe_api_error_response,
    build_cafe_error_response,
    run_with_env,
)
from .op_timer import wrap_tracked_http_effect

# Embedded Vite static assets & locale JSON bundle policies.
comptime CAFE_VITE_LOOKUP_SYMBOL: StaticString = "cafe_vite_asset_lookup"
comptime CAFE_STATIC_LOGICAL_CC: StaticString = "public, max-age=3600"
comptime CAFE_STATIC_IMMUTABLE_CC: StaticString = (
    "public, max-age=31536000, immutable"
)
comptime CAFE_I18N_PREFIX: StaticString = "/i18n/"
comptime CAFE_I18N_CC: StaticString = "public, max-age=3600"
comptime CAFE_I18N_POLICY = I18nJsonPolicy(CAFE_I18N_PREFIX, CAFE_I18N_CC)


# ---------------------------------------------------------------------------
# 1. Auto-Dispatched Static Assets & Locale JSON Sources
# ---------------------------------------------------------------------------


struct CafeViteStaticAssets(MerStaticAssetSource):
    """Auto-dispatched embedded Vite static asset source (`/static/*`)."""

    @staticmethod
    def try_serve[
        E: Movable & Deinitable,
        R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    ](scope: AsgiScope, c: EffectConstruction[MerError[E], R]) -> Optional[
        Effect[NoneType, MerError[E], R]
    ]:
        var assets = EmbeddedViteAssets[CAFE_VITE_LOOKUP_SYMBOL](
            ViteAssetPolicy(
                CAFE_STATIC_PREFIX,
                CAFE_STATIC_LOGICAL_CC,
                CAFE_STATIC_IMMUTABLE_CC,
            )
        )
        if not assets.matches_scope(scope):
            return None
        return serve_vite_effect[
            CAFE_VITE_LOOKUP_SYMBOL, MerError[E], R, mer_on_asgi_error[E]
        ](c, scope, assets)


def _mer_on_web_error[
    E: Movable & Deinitable
](var err: WebError) -> MerError[E]:
    return MerError[E].from_web(err)


struct CafeStaticI18nSource(MerLocaleBundleSource):
    """Auto-dispatched pure-Mojo `.rodata` locale JSON source (`/i18n/<lang>.json`).
    """

    @staticmethod
    def try_serve[
        E: Movable & Deinitable,
        R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    ](scope: AsgiScope, c: EffectConstruction[MerError[E], R]) -> Optional[
        Effect[NoneType, MerError[E], R]
    ]:
        if not CAFE_LOCALE_BUNDLE.matches_scope(scope, CAFE_I18N_POLICY):
            return None
        return CAFE_LOCALE_BUNDLE.serve_json_effect[
            MerError[E],
            R,
            mer_on_asgi_error[E],
            _mer_on_web_error[E],
            mer_on_memory_error[E],
        ](c, scope, CAFE_I18N_POLICY, CAFE_MAX_REQUEST_BODY_BYTES)


# ---------------------------------------------------------------------------
# 2. Cafe Security Policy (Delegating to `IdentitySecurityPolicy[CafeEnv]`)
# ---------------------------------------------------------------------------


struct CafeSecurityPolicy(
    Copyable, Defaultable, MerSecurityPolicy, Movable, UnsafeAuditedCapture
):
    """Cafe `MerSecurityPolicy` over `IdentitySecurityPolicy[CafeEnv]` with root role ACL.
    """

    comptime Env = CafeEnv

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def __init__(out self, *, copy: Self):
        pass

    def identity(self, req: MerRequest[CafeEnv]) -> MerIdentity:
        return IdentitySecurityPolicy[CafeEnv]().identity(req)

    def authenticated_userid(
        self, req: MerRequest[CafeEnv]
    ) -> Optional[String]:
        return IdentitySecurityPolicy[CafeEnv]().authenticated_userid(req)

    def permits(
        self,
        req: MerRequest[CafeEnv],
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> MerPermissionResult:
        var ident = self.identity(req)
        if len(acl_lineage) > 0:
            return ACLHelper.permits(acl_lineage, ident.principals, permission)
        var root_acl = List[MerAclAce]()
        root_acl.append(
            MerAclAce.allow_static("role:customer", "role:customer")
        )
        root_acl.append(
            MerAclAce.allow_static("role:operator", "role:customer")
        )
        root_acl.append(
            MerAclAce.allow_static("role:operator", "role:operator")
        )
        root_acl.append(
            MerAclAce.allow_static("role:OPERATOR", "role:customer")
        )
        root_acl.append(
            MerAclAce.allow_static("role:OPERATOR", "role:operator")
        )
        var lineage = List[List[MerAclAce]]()
        lineage.append(root_acl^)
        return ACLHelper.permits(lineage, ident.principals, permission)

    def remember(self, mut resp: MerResponse, userid: String):
        IdentitySecurityPolicy[CafeEnv]().remember(resp, userid)

    def forget(self, mut resp: MerResponse):
        IdentitySecurityPolicy[CafeEnv]().forget(resp)


# ---------------------------------------------------------------------------
# 3. Live SQL Operational Probe View (`/live*`, `/ready*`, `/health*`)
# ---------------------------------------------------------------------------


def _run_op_probe(
    var scope_opt: Optional[AsgiScope], mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var web_c: EffectConstruction[WebError, CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
        web_c = EffectConstruction[WebError, CafeEnv](
            env.memory().try_clone(), on_web_mem
        )
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    guard case .some(scope) = scope_opt else:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(503), "availability_probe_failed"), c.memory())
    try:
        var probe_eff = sql_readiness_async_effect[CafeEnv](
            web_c, env.sql_client()
        )
        var live_probe = LiveProbe[WebError, CafeEnv](
            String("orders-database"),
            PROBE_ROLE_READINESS,
            True,
            probe_eff^,
        )
        var op_opt = (
            env.availability().handle_operational_with_live_probe_effect[
                WebError,
                MerError[CafeError],
                CafeEnv,
                on_mer_asgi_err,
                on_mer_cafe_mem,
            ](
                c,
                scope,
                live_probe^,
                env.app_state().maintenance.traffic_ready(),
            )
        )
        if case .some(var eff) = op_opt^:
            return eff^.map_with_storage[Int, MerResponse, unit_to_committed](
                c, 0
            )
    except err:
        _ = err
    return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
        on_mer_cafe_mem
    ](mer_http_err(UInt16(503), "availability_probe_failed"), c.memory())


def op_probe_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Handle `/live`, `/livez`, `/ready`, `/readyz`, `/health`, `/healthz` with live SQL readiness.
    """
    return run_with_env[Optional[AsgiScope], _run_op_probe](req, req.scope())


# ---------------------------------------------------------------------------
# 4. Observability & Maintenance Tween (`under=INGRESS, over=EXCVIEW`)
# ---------------------------------------------------------------------------


def record_http_request_counter(mut env: CafeEnv):
    env.app_state().stats.inc_requests()
    try:
        env.prom_host().inc_counter(
            StringSpan("cafe_http_requests_total"),
            StringSpan("Total HTTP requests handled by Full-Stack Cafe"),
            UInt64(1),
        )
    except prom_err:
        _ = prom_err^


def wrap_otel_route(
    mut env: CafeEnv,
    path: String,
    scope_opt: Optional[AsgiScope],
    var inner: Effect[MerResponse, MerError[CafeError], CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Wrap HTTP route effect with child `Otel.span` inside parent W3C `Otel.envelope`.
    """
    var span_name = String("cafe.route ") + path
    var opts = OtelSpanOptions(OTEL_SPAN_INTERNAL).with_attribute(
        OtelAttribute.string_attr(String("http.route"), path)
    )
    var spanned = Otel.span[
        MerResponse, MerError[CafeError], CafeEnv, on_mer_cafe_mem
    ](inner^, span_name, opts^, env.memory())
    var parent_opt: Optional[OtelContext] = None
    if case .some(scope) = scope_opt:
        var otel_opt = OtelRequestContext.from_scope(scope)
        if case .some(octx) = otel_opt:
            if octx.is_valid:
                env.app_state().stats.inc_otel_spans()
                try:
                    parent_opt = Optional(octx.clone_context(env.otel()))
                except otel_err:
                    _ = otel_err
    if case .some(var parent_ctx) = parent_opt^:
        return Otel.envelope[
            MerResponse,
            MerError[CafeError],
            CafeEnv,
            on_mer_cafe_mem,
        ](parent_ctx^, spanned^, env.memory())
    return spanned^


struct _ObsTweenCap(Movable, UnsafeAuditedCapture):
    var path: String
    var scope_opt: Optional[AsgiScope]
    var is_probe: Bool
    var admission_class: UInt8
    var max_render_bytes: Int
    var inner: Effect[MerResponse, MerError[CafeError], CafeEnv]

    @staticmethod
    def audit_capture():
        AsgiScope.audit_capture()

    def __init__(
        out self,
        var path: String,
        scope_opt: Optional[AsgiScope],
        is_probe: Bool,
        admission_class: UInt8,
        max_render_bytes: Int,
        var inner: Effect[MerResponse, MerError[CafeError], CafeEnv],
    ):
        self.path = path^
        self.scope_opt = scope_opt
        self.is_probe = is_probe
        self.admission_class = admission_class
        self.max_render_bytes = max_render_bytes
        self.inner = inner^

    def into_parts(
        deinit self,
    ) -> Tuple[
        String,
        Optional[AsgiScope],
        Bool,
        UInt8,
        Int,
        Effect[MerResponse, MerError[CafeError], CafeEnv],
    ]:
        return (
            self.path^,
            self.scope_opt,
            self.is_probe,
            self.admission_class,
            self.max_render_bytes,
            self.inner^,
        )


def _recover_obs_error(
    max_render_bytes: Int,
    var err: MerError[CafeError],
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var resp = build_cafe_error_response(
        err^,
        env.sql_control_memory(),
        env.asgi_payload_allocator(),
        max_render_bytes,
    )
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        _ = resp^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
        on_mer_cafe_mem
    ](resp^, mem)


def _run_cafe_obs_tween(
    var cap: _ObsTweenCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var path, scope_opt, is_probe, admission_class, max_render_bytes, inner = (
        cap^.into_parts()
    )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except mem_err:
        _ = inner^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    record_http_request_counter(env)
    var admitted: Effect[MerResponse, MerError[CafeError], CafeEnv]
    if is_probe:
        admitted = inner^
    else:
        try:
            admitted = maintenance_admit_effect[
                MerResponse,
                MerError[CafeError],
                CafeEnv,
                on_mer_maint_rejected,
                on_mer_cafe_mem,
            ](c, env.app_state().maintenance, admission_class, inner^)
        except mem_err:
            return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
                mem_err^, on_mer_cafe_mem
            )
    var spanned = wrap_otel_route(env, path, scope_opt, admitted^)
    return wrap_tracked_http_effect(c, env, spanned^).catch_all_with_storage[
        Int, _recover_obs_error
    ](c, max_render_bytes)


def cafe_observability_tween(
    mut req: MerRequest[CafeEnv],
    next: MerHandler[CafeError, CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Pyramid tween (`under=INGRESS, over=EXCVIEW`) running metrics, maintenance, OTel, and tracker.
    """
    var path = req.path()
    var method = req.method()
    var is_probe = Bool(match_operational_path(StringSpan(path)))
    var admission_class = ADMISSION_READ
    if is_probe:
        admission_class = ADMISSION_OPERATIONAL
    elif (
        req.matched_route_name() == "pickup_stream"
        or StringSpan(path) == CAFE_ROUTES.path["dashboard_stream"]()
    ):
        admission_class = ADMISSION_NEW_SESSION
    elif method != "GET" and method != "HEAD" and method != "OPTIONS":
        admission_class = ADMISSION_MUTATION
    var inner = next(req)
    return run_with_env[_ObsTweenCap, _run_cafe_obs_tween](
        req,
        _ObsTweenCap(
            path^,
            req.scope(),
            is_probe,
            admission_class,
            req.max_render_bytes,
            inner^,
        ),
    )


# ---------------------------------------------------------------------------
# 5. Exception, NotFound & Forbidden Views
# ---------------------------------------------------------------------------


def cafe_exception_view(
    mut req: MerRequest[CafeEnv], var err: MerError[CafeError]
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Translate domain/HTTP/web/ASGI errors into redacted Cafe JSON preserving RFC 9110 headers.
    """
    var resp = build_cafe_error_response(
        err^,
        req.construction_memory(),
        req.payload_allocator(),
        req.max_render_bytes,
    )
    return req.succeed[MerResponse, CafeError](resp^)


def cafe_notfound_view(
    mut req: MerRequest[CafeEnv], var err: MerError[CafeError]
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Return redacted 404 JSON for unmatched routes."""
    _ = err^
    var resp = build_cafe_api_error_response(
        UInt16(404),
        "not_found",
        req.construction_memory(),
        req.payload_allocator(),
        req.max_render_bytes,
    )
    return req.succeed[MerResponse, CafeError](resp^)


def cafe_forbidden_view(
    mut req: MerRequest[CafeEnv], var err: MerError[CafeError]
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Return 401 when unauthenticated, 403 `csrf_required` on CSRF failure, or 403 `forbidden`.
    """
    var status = UInt16(403)
    var code: StaticString = "forbidden"
    if err.is_csrf():
        code = "csrf_required"
    else:
        var authed = False
        if case .some(ref g) = req.identity_grant():
            authed = g.authenticated
        if not authed:
            status = UInt16(401)
            code = "unauthorized"
    _ = err^
    var resp = build_cafe_api_error_response(
        status,
        code,
        req.construction_memory(),
        req.payload_allocator(),
        req.max_render_bytes,
    )
    return req.succeed[MerResponse, CafeError](resp^)
