"""Compile-time monomorphized Pyramid View Deriver pipeline for `@mpkgs/mer`
(`mer.views.derivers`).

Implements Pyramid `2.2.dev0`'s canonical View Deriver chain as zero-vtable `thin` higher-order
wrappers evaluated from outermost (`INGRESS`) to innermost (`VIEW`):
  `predicated -> secured -> csrf -> owrapped -> http_cached -> decorated -> [custom] -> rendered -> mapped -> view`

Includes `trait MerViewDeriver` for custom Pyramid view derivers registered via
`Configurator.add_view_deriver[name, Deriver, over=..., under=...]()`, plus all built-in
deriver combinators (`predicated_view_deriver`, `secured_view_deriver`, `csrf_view_deriver`,
`owrapped_view_deriver`, `http_cache_view_deriver`, `decorated_view_deriver`,
`rendered_view_deriver`, `mapped_view_deriver`, `apply_view_derivers`, `DerivedView`).
"""

from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    HasWallClock,
    Outcome,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_server_web import ascii_lower_eq
from ..config import (
    HasMerRequest,
    MerConfigSpec,
    NO_PERMISSION_REQUIRED,
    static_str_eq,
)
from ..http import MerError, MerRequest, MerResponse
from ..http.response import _mer_on_memory
from .compose import (
    MerEnvHandler,
    MerHandler,
    MerTypedHandler,
    MerViewMiddleware,
    identity_view_middleware,
    wrap_merge_response_draft,
)
from .view_spec import HTTP_CACHE_DISABLED


# ---------------------------------------------------------------------------
# 0. Pyramid Custom View Deriver Trait (`MerViewDeriver`)
# ---------------------------------------------------------------------------


trait MerViewDeriver:
    """Zero-vtable Pyramid view deriver composed in comptime topological `INGRESS..VIEW` order.

    Registered via `Configurator.add_view_deriver[name, Deriver, over=..., under=...]()`
    and executed natively inside MER's unified `MAIN` dispatch pipeline.
    """

    @staticmethod
    def derive[
        Cfg: MerConfigSpec,
        ViewIdx: Int,
        E: Movable & Deinitable,
        R: HasMerRequest & Deinitable,
        inner: MerEnvHandler[E, R],
    ](mut env: R) -> Effect[MerResponse, MerError[E], R]:
        ...


# ---------------------------------------------------------------------------
# 1. Deriver Configuration Descriptor (`DeriverContext`)
# ---------------------------------------------------------------------------


struct DeriverContext(
    Copyable, Equatable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time & runtime configuration for Pyramid's built-in View Deriver stages.
    """

    var permission: StaticString
    var require_csrf: Bool
    var exempt_csrf: Bool
    var http_cache_secs: Int
    var renderer_name: StaticString
    var wrapper_name: StaticString

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        permission: StaticString = StaticString(""),
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        http_cache_secs: Int = HTTP_CACHE_DISABLED,
        renderer_name: StaticString = StaticString(""),
        wrapper_name: StaticString = StaticString(""),
    ):
        self.permission = permission
        self.require_csrf = require_csrf
        self.exempt_csrf = exempt_csrf
        self.http_cache_secs = http_cache_secs
        self.renderer_name = renderer_name
        self.wrapper_name = wrapper_name

    @staticmethod
    def default() -> Self:
        return Self()

    def needs_security(self) -> Bool:
        return len(self.permission.as_bytes()) > 0 and not static_str_eq(
            self.permission, NO_PERMISSION_REQUIRED
        )

    def needs_csrf(self) -> Bool:
        return self.require_csrf and not self.exempt_csrf

    def needs_http_cache(self) -> Bool:
        return self.http_cache_secs >= 0

    def needs_wrapper(self) -> Bool:
        return len(self.wrapper_name.as_bytes()) > 0

    def needs_renderer(self) -> Bool:
        return len(self.renderer_name.as_bytes()) > 0

    def __eq__(self, other: Self) -> Bool:
        return (
            static_str_eq(self.permission, other.permission)
            and self.require_csrf == other.require_csrf
            and self.exempt_csrf == other.exempt_csrf
            and self.http_cache_secs == other.http_cache_secs
            and static_str_eq(self.renderer_name, other.renderer_name)
            and static_str_eq(self.wrapper_name, other.wrapper_name)
        )


# ---------------------------------------------------------------------------
# 2. Canonical Zero-Vtable `thin` Deriver Callback Types & Defaults
# ---------------------------------------------------------------------------

comptime PermissionCheckFn = def(MerRequest, StaticString) thin -> Bool

comptime CsrfCheckFn = def(MerRequest) thin -> Bool

comptime ViewPredicateFn = def(MerRequest) thin -> Bool

comptime WrapperResponseFn = def(
    StaticString, var MerResponse
) thin -> MerResponse

comptime ResponseRenderFn = def(
    StaticString, var MerResponse
) thin -> MerResponse


def allow_all_permission(req: MerRequest, permission: StaticString) -> Bool:
    """Default permissive permission callback (allows all permissions)."""
    _ = req.is_live()
    _ = permission
    return True


def deny_all_permission(req: MerRequest, permission: StaticString) -> Bool:
    """Strict deny-all permission callback useful for fail-closed policies and tests.
    """
    _ = req.is_live()
    _ = permission
    return False


def always_true_view_predicate(req: MerRequest) -> Bool:
    """Default view predicate callback returning True unconditionally."""
    _ = req.is_live()
    return True


def default_csrf_header_check(req: MerRequest) -> Bool:
    """Default Pyramid-compatible CSRF check: honors verified `ProtectedRequestGrant`
    from `identity_rs` first, falling back to non-empty `X-CSRF-Token` header.
    """
    if req.antiforgery_verified():
        return True
    if case .some(token) = req.header("x-csrf-token"):
        return token.byte_length() > 0
    return False


def noop_wrapper_response(
    wrapper_name: StaticString, var resp: MerResponse
) -> MerResponse:
    """Default pass-through wrapper view transform."""
    _ = wrapper_name
    return resp^


def identity_response_render(
    renderer_name: StaticString, var resp: MerResponse
) -> MerResponse:
    """Default pass-through response renderer."""
    _ = renderer_name
    return resp^


# ---------------------------------------------------------------------------
# 3. RFC 9110 Safe Methods & Exact IMF-Fixdate Formatter (`Expires`)
# ---------------------------------------------------------------------------


def is_safe_http_method(method: String) -> Bool:
    """Return True for RFC 9110 Section 9.2.1 safe HTTP methods (`GET`/`HEAD`/`OPTIONS`/`TRACE`).
    """
    var b = method.as_bytes()
    return (
        ascii_lower_eq(b, "GET")
        or ascii_lower_eq(b, "HEAD")
        or ascii_lower_eq(b, "OPTIONS")
        or ascii_lower_eq(b, "TRACE")
    )


def is_csrf_unsafe_method(method: String) -> Bool:
    """Return True for HTTP methods subject to CSRF verification (`POST`/`PUT`/`PATCH`/`DELETE`, etc.).
    """
    return not is_safe_http_method(method)


def _write_two_digits(mut out: String, v: Int64):
    var tens = UInt8(48 + Int(v // 10))
    var ones = UInt8(48 + Int(v % 10))
    out += chr(Int(tens))
    out += chr(Int(ones))


def _write_four_digits(mut out: String, v: Int64):
    var d0 = Int((v // 1000) % 10)
    var d1 = Int((v // 100) % 10)
    var d2 = Int((v // 10) % 10)
    var d3 = Int(v % 10)
    out += chr(48 + d0)
    out += chr(48 + d1)
    out += chr(48 + d2)
    out += chr(48 + d3)


def _weekday_name(dow: Int64) -> StaticString:
    if dow == 0:
        return StaticString("Sun")
    if dow == 1:
        return StaticString("Mon")
    if dow == 2:
        return StaticString("Tue")
    if dow == 3:
        return StaticString("Wed")
    if dow == 4:
        return StaticString("Thu")
    if dow == 5:
        return StaticString("Fri")
    return StaticString("Sat")


def _month_name(month: Int64) -> StaticString:
    if month == 1:
        return StaticString("Jan")
    if month == 2:
        return StaticString("Feb")
    if month == 3:
        return StaticString("Mar")
    if month == 4:
        return StaticString("Apr")
    if month == 5:
        return StaticString("May")
    if month == 6:
        return StaticString("Jun")
    if month == 7:
        return StaticString("Jul")
    if month == 8:
        return StaticString("Aug")
    if month == 9:
        return StaticString("Sep")
    if month == 10:
        return StaticString("Oct")
    if month == 11:
        return StaticString("Nov")
    return StaticString("Dec")


def format_http_date_utc(unix_secs: Int64) -> String:
    """Format `unix_secs` (seconds since Unix epoch) as an exact RFC 9110 §5.6.7 IMF-fixdate
    (e.g. `Thu, 01 Jan 1970 00:00:00 GMT`) using Howard Hinnant's Gregorian civil-from-days math.
    """
    var secs_per_day = Int64(86400)
    var days = unix_secs // secs_per_day
    var rem = unix_secs - days * secs_per_day
    if rem < 0:
        days -= 1
        rem += secs_per_day

    var hour = rem // Int64(3600)
    var rem_min = rem - hour * Int64(3600)
    var minute = rem_min // Int64(60)
    var second = rem_min - minute * Int64(60)

    # 1970-01-01 (day 0) was a Thursday (4 when Sunday=0).
    var dow = ((days + Int64(4)) % Int64(7) + Int64(7)) % Int64(7)

    # Howard Hinnant civil-from-days Gregorian calendar conversion.
    var z = days + Int64(719468)
    var era = z // Int64(146097)
    var doe = z - era * Int64(146097)
    var yoe = (
        doe - doe // Int64(1460) + doe // Int64(36524) - doe // Int64(146096)
    ) // Int64(365)
    var y = yoe + era * Int64(400)
    var doy = doe - (Int64(365) * yoe + yoe // Int64(4) - yoe // Int64(100))
    var mp = (Int64(5) * doy + Int64(2)) // Int64(153)
    var day = doy - (Int64(153) * mp + Int64(2)) // Int64(5) + Int64(1)
    var month = mp + (Int64(3) if mp < Int64(10) else Int64(-9))
    if month <= Int64(2):
        y += Int64(1)

    var out = String("")
    out += String(_weekday_name(dow))
    out += ", "
    _write_two_digits(out, day)
    out += " "
    out += String(_month_name(month))
    out += " "
    _write_four_digits(out, y)
    out += " "
    _write_two_digits(out, hour)
    out += ":"
    _write_two_digits(out, minute)
    out += ":"
    _write_two_digits(out, second)
    out += " GMT"
    return out^


def apply_http_cache_headers(
    var resp: MerResponse,
    http_cache_secs: Int,
    now_unix_secs: Optional[Int64] = None,
) -> MerResponse:
    """Stamp Pyramid `http_cache` headers onto `resp` if `Cache-Control` is not already set.

    - `http_cache_secs < 0`: disabled (returns `resp` untouched).
    - `http_cache_secs == 0`: stamps `Cache-Control: no-cache, no-store, must-revalidate`.
    - `http_cache_secs > 0`: stamps `Cache-Control: max-age=<N>` and RFC 9110 `Expires`.
    """
    if http_cache_secs < 0:
        return resp^
    var already_has_cc = (
        resp.cache_control.byte_length() > 0 or resp.has_header("cache-control")
    )
    if already_has_cc:
        return resp^

    if http_cache_secs == 0:
        resp.cache_control = String("no-cache, no-store, must-revalidate")
        return resp^

    resp.cache_control = String("max-age=") + String(http_cache_secs)
    if not resp.has_header("expires"):
        var base_secs = Int64(0)
        if case .some(now_secs) = now_unix_secs:
            base_secs = now_secs
        resp = resp^.set_header(
            String("expires"),
            format_http_date_utc(base_secs + Int64(http_cache_secs)),
        )
    return resp^


# ---------------------------------------------------------------------------
# 4. Internal Thin Map/Bind Adapters for Deriver Stages
# ---------------------------------------------------------------------------


def _apply_owrap_response[
    WrapperName: StaticString, WrapFn: WrapperResponseFn
](cap: NoneType, var resp: MerResponse) -> MerResponse:
    _ = cap
    return WrapFn(WrapperName, resp^)


def _apply_http_cache_static[
    HttpCacheSecs: Int, NowUnixSecs: Int64
](cap: NoneType, var resp: MerResponse) -> MerResponse:
    _ = cap
    return apply_http_cache_headers(resp^, HttpCacheSecs, NowUnixSecs)


def _apply_http_cache_clock[
    E: Movable & Deinitable,
    R: HasWallClock & Deinitable,
    HttpCacheSecs: Int,
](cap: NoneType, var resp: MerResponse, mut env: R) -> Effect[
    MerResponse, MerError[E], R
]:
    _ = cap
    var now_secs: Optional[Int64]
    try:
        var utc = env.wall_clock().now().take()
        now_secs = utc.value() // Int64(1000)
    except:
        now_secs = None
    var updated = apply_http_cache_headers(resp^, HttpCacheSecs, now_secs)
    var c: EffectConstruction[MerError[E], R]
    try:
        c = EffectConstruction[MerError[E], R].from_environment(
            env, _mer_on_memory[E]
        )
    except mem_err:
        _ = updated^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    return Effect[MerResponse, MerError[E], R].from_result_once_with_storage(
        c, Outcome[MerResponse, MerError[E]].success(updated^)
    )


def _apply_response_render[
    RendererName: StaticString, RenderFn: ResponseRenderFn
](cap: NoneType, var resp: MerResponse) -> MerResponse:
    _ = cap
    return RenderFn(RendererName, resp^)


def _apply_typed_render[
    A: Movable & Deinitable,
    RendererName: StaticString,
    RenderValue: def(StaticString, var A) thin -> MerResponse,
](cap: NoneType, var val: A) -> MerResponse:
    _ = cap
    return RenderValue(RendererName, val^)


# ---------------------------------------------------------------------------
# 5. Composable Pyramid View Deriver Stages (Zero Vtables, Zero Cost When Disabled)
# ---------------------------------------------------------------------------


def predicated_view_deriver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Enabled: Bool,
    CheckPredicate: ViewPredicateFn,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `predicated_view` deriver: fails with `MerError.not_found()` if predicate mismatches.
    """
    comptime if Enabled:
        if not CheckPredicate(req):
            return req.fail[MerResponse, E, R](
                MerError[E].not_found(String("view predicate mismatch"))
            )
    return Inner(req)


def secured_view_deriver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Permission: StaticString,
    CheckPermission: PermissionCheckFn,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `secured_view` deriver: enforces `Permission` via `CheckPermission`.

    Emits zero runtime code when `Permission == ""` or `Permission == NO_PERMISSION_REQUIRED`.
    Raises `MerError.forbidden()` on denial.
    """
    comptime if len(Permission.as_bytes()) > 0 and not static_str_eq(
        Permission, NO_PERMISSION_REQUIRED
    ):
        if not CheckPermission(req, Permission):
            return req.fail[MerResponse, E, R](
                MerError[E].forbidden(
                    String("unauthorized: failed permission check: ")
                    + String(Permission)
                )
            )
    return Inner(req)


def csrf_view_deriver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    RequireCsrf: Bool,
    ExemptCsrf: Bool,
    CheckCsrf: CsrfCheckFn,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `csrf_view` deriver: checks CSRF on unsafe methods (`POST`/`PUT`/`PATCH`/`DELETE`).

    Emits zero runtime code when `not RequireCsrf` or `ExemptCsrf == True`.
    Raises `MerError.csrf_rejected()` on verification failure.
    """
    comptime if RequireCsrf and not ExemptCsrf:
        if is_csrf_unsafe_method(req.method()):
            if not CheckCsrf(req):
                return req.fail[MerResponse, E, R](
                    MerError[E].csrf_rejected(
                        String("CSRF verification failed for method: ")
                        + req.method()
                    )
                )
    return Inner(req)


def owrapped_view_deriver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    WrapperName: StaticString,
    WrapFn: WrapperResponseFn,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `owrapped_view` deriver: transforms inner response through named wrapper view.
    """
    comptime if len(WrapperName.as_bytes()) == 0:
        return Inner(req)
    else:
        var c: EffectConstruction[MerError[E], R]
        try:
            c = req.effect_construction[E, R]()
        except mem_err:
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var eff = Inner(req)
        return eff^.map_with_storage[
            NoneType,
            MerResponse,
            _apply_owrap_response[WrapperName, WrapFn],
        ](c, NoneType())


def http_cache_view_deriver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    HttpCacheSecs: Int,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `http_cached_view` deriver stamping `Cache-Control` (and `Expires` when `> 0`)
    if not already set on `MerResponse`. Emits zero runtime code when `HttpCacheSecs < 0`.
    """
    comptime if HttpCacheSecs < 0:
        return Inner(req)
    else:
        var c: EffectConstruction[MerError[E], R]
        try:
            c = req.effect_construction[E, R]()
        except mem_err:
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var eff = Inner(req)
        return eff^.map_with_storage[
            NoneType,
            MerResponse,
            _apply_http_cache_static[HttpCacheSecs, Int64(0)],
        ](c, NoneType())


def http_cache_view_deriver_at[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    HttpCacheSecs: Int,
    NowUnixSecs: Int64,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Variant of `http_cache_view_deriver` anchored to an explicit Unix timestamp `NowUnixSecs`.
    """
    comptime if HttpCacheSecs < 0:
        return Inner(req)
    else:
        var c: EffectConstruction[MerError[E], R]
        try:
            c = req.effect_construction[E, R]()
        except mem_err:
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var eff = Inner(req)
        return eff^.map_with_storage[
            NoneType,
            MerResponse,
            _apply_http_cache_static[HttpCacheSecs, NowUnixSecs],
        ](c, NoneType())


def http_cache_view_deriver_with_clock[
    E: Movable & Deinitable,
    R: HasWallClock & Deinitable,
    HttpCacheSecs: Int,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Wall-clock-backed `http_cached_view` deriver computing `Expires` from `R`'s `WallClock`.
    """
    comptime if HttpCacheSecs < 0:
        return Inner(req)
    else:
        var c: EffectConstruction[MerError[E], R]
        try:
            c = req.effect_construction[E, R]()
        except mem_err:
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var eff = Inner(req)
        return eff^.flat_map_with_storage[
            NoneType,
            MerResponse,
            _apply_http_cache_clock[E, R, HttpCacheSecs],
        ](c, NoneType())


def decorated_view_deriver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    HasDecorator: Bool,
    Decorator: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `decorated_view` deriver: applies optional `thin` view decorator middleware.
    """
    comptime if HasDecorator:
        return Decorator(req, Inner)
    return Inner(req)


def rendered_view_deriver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    RendererName: StaticString,
    RenderFn: ResponseRenderFn,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `rendered_view` deriver over `MerHandler[E, R]` (zero code when `RendererName == ""`).
    """
    comptime if len(RendererName.as_bytes()) == 0:
        return Inner(req)
    else:
        var c: EffectConstruction[MerError[E], R]
        try:
            c = req.effect_construction[E, R]()
        except mem_err:
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var eff = Inner(req)
        return eff^.map_with_storage[
            NoneType,
            MerResponse,
            _apply_response_render[RendererName, RenderFn],
        ](c, NoneType())


def rendered_typed_view_deriver[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    RendererName: StaticString,
    RenderValue: def(StaticString, var A) thin -> MerResponse,
    Inner: MerTypedHandler[A, E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `rendered_view` deriver adapting a typed `MerTypedHandler[A, E, R]` into `MerResponse`.
    """
    var c: EffectConstruction[MerError[E], R]
    try:
        c = req.effect_construction[E, R]()
    except mem_err:
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var eff = Inner(req)
    return eff^.map_with_storage[
        NoneType,
        MerResponse,
        _apply_typed_render[A, RendererName, RenderValue],
    ](c, NoneType())


def mapped_view_deriver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `mapped_view` deriver invoking `Inner` and merging any staged `req.response` draft.
    """
    return wrap_merge_response_draft[E, R, Inner](req)


# ---------------------------------------------------------------------------
# 6. Complete Composed Pyramid View Deriver Chain (`apply_view_derivers`)
# ---------------------------------------------------------------------------


def apply_view_derivers[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Ctx: DeriverContext,
    Inner: MerHandler[E, R],
    CheckPermission: PermissionCheckFn = allow_all_permission,
    CheckCsrf: CsrfCheckFn = default_csrf_header_check,
    PredicateEnabled: Bool = False,
    CheckPredicate: ViewPredicateFn = always_true_view_predicate,
    WrapFn: WrapperResponseFn = noop_wrapper_response,
    HasDecorator: Bool = False,
    Decorator: MerViewMiddleware[E, R] = identity_view_middleware[E, R],
    RenderFn: ResponseRenderFn = identity_response_render,
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Compose Pyramid's complete built-in View Deriver pipeline at compile time:
      `predicated -> secured -> csrf -> owrapped -> http_cached -> decorated -> rendered -> mapped -> view`

    All disabled stages compile away via `comptime if`, emitting zero runtime overhead.
    """
    comptime stage_mapped: MerHandler[E, R] = mapped_view_deriver[E, R, Inner]
    comptime stage_rendered: MerHandler[E, R] = rendered_view_deriver[
        E, R, Ctx.renderer_name, RenderFn, stage_mapped
    ]
    comptime stage_decorated: MerHandler[E, R] = decorated_view_deriver[
        E, R, HasDecorator, Decorator, stage_rendered
    ]
    comptime stage_cached: MerHandler[E, R] = http_cache_view_deriver[
        E, R, Ctx.http_cache_secs, stage_decorated
    ]
    comptime stage_wrapped: MerHandler[E, R] = owrapped_view_deriver[
        E, R, Ctx.wrapper_name, WrapFn, stage_cached
    ]
    comptime stage_csrf: MerHandler[E, R] = csrf_view_deriver[
        E, R, Ctx.require_csrf, Ctx.exempt_csrf, CheckCsrf, stage_wrapped
    ]
    comptime stage_secured: MerHandler[E, R] = secured_view_deriver[
        E, R, Ctx.permission, CheckPermission, stage_csrf
    ]
    return predicated_view_deriver[
        E, R, PredicateEnabled, CheckPredicate, stage_secured
    ](req)


struct DerivedView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Ctx: DeriverContext,
    Inner: MerHandler[E, R],
    CheckPermission: PermissionCheckFn = allow_all_permission,
    CheckCsrf: CsrfCheckFn = default_csrf_header_check,
    PredicateEnabled: Bool = False,
    CheckPredicate: ViewPredicateFn = always_true_view_predicate,
    WrapFn: WrapperResponseFn = noop_wrapper_response,
    HasDecorator: Bool = False,
    Decorator: MerViewMiddleware[E, R] = identity_view_middleware[E, R],
    RenderFn: ResponseRenderFn = identity_response_render,
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-sized type-level wrapper around `apply_view_derivers` for `Configurator.add_view`.
    """

    comptime Handler: MerHandler[Self.E, Self.R] = apply_view_derivers[
        Self.E,
        Self.R,
        Self.Ctx,
        Self.Inner,
        Self.CheckPermission,
        Self.CheckCsrf,
        Self.PredicateEnabled,
        Self.CheckPredicate,
        Self.WrapFn,
        Self.HasDecorator,
        Self.Decorator,
        Self.RenderFn,
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(
        mut req: MerRequest,
    ) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return apply_view_derivers[
            Self.E,
            Self.R,
            Self.Ctx,
            Self.Inner,
            Self.CheckPermission,
            Self.CheckCsrf,
            Self.PredicateEnabled,
            Self.CheckPredicate,
            Self.WrapFn,
            Self.HasDecorator,
            Self.Decorator,
            Self.RenderFn,
        ](req)
