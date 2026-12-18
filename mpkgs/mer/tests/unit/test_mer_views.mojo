"""Unit tests for `@mpkgs/mer` Phase 4 Views subsystem (`mer.views`).

Covers:
1. `MerViewOptions`, compile-time `ViewDefaults`, and `RouteGroup` (prefixed routes, default
   renderer/permission/CSRF inheritance, per-view overrides, `MerIntrospector` + `MerUrlDispatcher`).
2. Zero-vtable higher-order `thin` view composition (`view_with`, `view_with_1`..`view_with_4`,
   `ComposedView1`/`ComposedView2`, `MerComposedView` / `pipe_views`, `wrap_before_response`,
   `wrap_after_response`, `wrap_merge_response_draft`).
3. Pyramid bitmask predicate weight ordering (`MAX_PREDICATE_ORDER = 1 << 30`, exact score and
   specificity order formula) and built-in `ViewPredicate`s (method, accept, content-type, header,
   query param, XHR, containment, physical path, `not_view_predicate`, `and_view_predicate`).
4. `MerMultiView` specificity ordering, registration tie-breaking, wildcard matching, RFC 9110
   `405 Method Not Allowed` + `Allow` header, `HEAD`->`GET`, and `Accept` negotiation + `406 Not
   Acceptable` delegating directly to `asgi.negotiation`.
5. Compile-time monomorphized View Derivers (`secured_view_deriver`, `csrf_view_deriver`,
   `http_cache_view_deriver`, `format_http_date_utc`, and full `apply_view_derivers` chain).
6. `MerExceptionDispatcher` (`append_slash=True` `301 Moved Permanently` redirect preserving
   query strings, custom 404/403/422/4xx/5xx/domain exception specificity, and
   `default_exception_response` RFC 9457 `application/problem+json` vs `text/plain` negotiation)
   with 0-leak regional memory verification.
"""

from std.testing import assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    Defect,
    Effect,
    EffectConstruction,
    FailurePolicy,
    Finalization,
    HasMemory,
    PreparedMemory,
    ProviderFailure,
    Refusal,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    ASGI_METHOD_GET,
    ASGI_METHOD_POST,
    PROBLEM_JSON_CONTENT_TYPE,
)
from mer.config import (
    DERIVER_DECORATED,
    DERIVER_HTTP_CACHED,
    DERIVER_RENDERED,
    HasMerRequest,
    MER_EXT_NONE,
    MerConfigSpec,
    MerSegmentPlan,
    MerSlotLayout,
    NO_PERMISSION_REQUIRED,
    carve_mer_segments,
    check_mer_zero_leaks,
    env_effect_construction,
    env_succeed,
)
from mer.configurator import Configurator
from mer.dispatch import dispatch_configured_pipeline
from mer.http import (
    HttpError,
    MER_CT_TEXT_PLAIN,
    MerError,
    MerRequest,
    MerResponse,
)
from mer.routing import MerUrlDispatcher
from mer.security import AllowAllSecurityPolicy
from mer.testing import DummyTestEnv, MerDummyMemory, run_test_effect
from mer.tweens import wrap_request_lifecycle_ensuring
from mer.view_spec import RouteGroup, ViewDefaults
from mer.views import (
    AcceptViewPredicate,
    AlwaysTrueViewPredicate,
    ComposedView1,
    ComposedView2,
    ContainmentViewPredicate,
    ContentTypeViewPredicate,
    DecoratorBinding,
    DeriverContext,
    HTTP_CACHE_DISABLED,
    HeaderViewPredicate,
    MAX_PREDICATE_ORDER,
    MerEnvHandler,
    MerExceptionDispatcher,
    MerExceptionViewEntry,
    MerHandler,
    MerMultiView,
    MerViewDeriver,
    MerViewOptions,
    PRED_BIT_ACCEPT,
    PRED_BIT_HEADER,
    PRED_BIT_METHOD,
    PRED_BIT_ROUTE,
    PRED_BIT_XHR,
    ParamViewPredicate,
    PhysicalPathViewPredicate,
    RequestMethodViewPredicate,
    XhrViewPredicate,
    and_view_predicate,
    apply_view_derivers,
    compute_predicate_order,
    compute_predicate_order_from_mask,
    compute_predicate_score,
    csrf_view_deriver,
    default_csrf_header_check,
    default_exception_response,
    deny_all_permission,
    format_http_date_utc,
    http_cache_view_deriver,
    http_cache_view_deriver_at,
    not_view_predicate,
    pipe_views,
    predicate_bit_mask,
    secured_view_deriver,
    view_with_1,
    view_with_2,
)


# ---------------------------------------------------------------------------
# Test Support Types (Regional Budget, Dummy Environment, Failure Policy)
# ---------------------------------------------------------------------------


def _make_views_test_plan() -> MerSegmentPlan:
    var slots = MerSlotLayout(
        driver_slots=32,
        driver_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
        cleanup_slots=8,
        cleanup_slot_bytes=2048,
        control_slots=8,
        control_slot_bytes=2048,
        cache_slots=0,
        cache_slot_bytes=0,
    )
    return MerSegmentPlan(
        total_root_bytes=2 * 1024 * 1024,
        root_alignment=CACHE_LINE_ALIGNMENT,
        slots=slots,
        asgi_rust_bytes=256 * 1024,
        asgi_rust_alignment=CACHE_LINE_ALIGNMENT,
        driver_alignment=CACHE_LINE_ALIGNMENT,
        payload_alignment=CACHE_LINE_ALIGNMENT,
        cleanup_alignment=CACHE_LINE_ALIGNMENT,
        control_alignment=CACHE_LINE_ALIGNMENT,
    )


struct _ViewsTestEnv(HasMemory, UnsafeAuditedCapture):
    var mem: PreparedMemory

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedMemory]()

    def __init__(out self, var mem: PreparedMemory):
        self.mem = mem^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


struct _ViewsFailurePolicy[DomainErr: Movable & Deinitable = NoneType](
    Copyable, FailurePolicy, Movable
):
    comptime E = MerError[Self.DomainErr]

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> MerError[Self.DomainErr]:
        return MerError[Self.DomainErr].from_memory(reason.memory_error())

    def interruption(self) -> MerError[Self.DomainErr]:
        return MerError[Self.DomainErr].config(String("interrupted"))

    def provider_failure(
        self, reason: ProviderFailure
    ) -> MerError[Self.DomainErr]:
        _ = reason
        return MerError[Self.DomainErr].config(String("provider_failure"))

    def defect(self, var reason: Defect) -> MerError[Self.DomainErr]:
        _ = reason^
        return MerError[Self.DomainErr].config(String("defect"))

    def finalization(
        self, var reason: Finalization[MerError[Self.DomainErr]]
    ) -> MerError[Self.DomainErr]:
        _ = reason^
        return MerError[Self.DomainErr].config(String("finalization"))


struct _ViewA:
    pass


struct _ViewB:
    pass


struct _ViewHealth:
    pass


def _contains(haystack: String, needle: StaticString) -> Bool:
    var hb = haystack.as_bytes()
    var nb = needle.as_bytes()
    var n = len(hb)
    var m = len(nb)
    if m == 0:
        return True
    if m > n:
        return False
    for i in range(n - m + 1):
        var ok = True
        for j in range(m):
            if hb[i + j] != nb[j]:
                ok = False
                break
        if ok:
            return True
    return False


# ---------------------------------------------------------------------------
# Thin Sample Views, Middlewares, Hooks & Deriver Callbacks
# ---------------------------------------------------------------------------


def _append_trace_token(
    var resp: MerResponse, token: StaticString
) -> MerResponse:
    var next_val: String
    if case .some(existing) = resp.header("x-trace"):
        next_val = existing + String(">") + String(token)
    else:
        next_val = String(token)
    return resp^.set_header(String("X-Trace"), next_val)


def _trace_after_w1(cap: NoneType, var resp: MerResponse) -> MerResponse:
    _ = cap
    return _append_trace_token(resp^, "w1:after")


def _trace_after_w2(cap: NoneType, var resp: MerResponse) -> MerResponse:
    _ = cap
    return _append_trace_token(resp^, "w2:after")


def _base_trace_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[NoneType], _ViewsTestEnv]:
    var seed = String("inner")
    if case .some(pre) = req.response.header("x-before"):
        seed = pre + String(">inner")
    var resp = MerResponse.text(String("ok")).set_header(
        String("X-Trace"), seed
    )
    return req.succeed[MerResponse, NoneType, _ViewsTestEnv](resp^)


def _mw_w1(
    mut req: MerRequest,
    next: MerHandler[NoneType, _ViewsTestEnv],
) -> Effect[MerResponse, MerError[NoneType], _ViewsTestEnv]:
    var prev = String("w1:before")
    if case .some(existing) = req.response.header("x-before"):
        prev = existing + String(">w1:before")
    req.response.set_header(String("X-Before"), prev)
    var c: EffectConstruction[MerError[NoneType], _ViewsTestEnv]
    try:
        c = req.effect_construction[NoneType, _ViewsTestEnv]()
    except mem_err:
        return req.fail[MerResponse, NoneType, _ViewsTestEnv](
            MerError[NoneType].from_memory(mem_err)
        )
    return next(req).map_with_storage[NoneType, MerResponse, _trace_after_w1](
        c, NoneType()
    )


def _mw_w2(
    mut req: MerRequest,
    next: MerHandler[NoneType, _ViewsTestEnv],
) -> Effect[MerResponse, MerError[NoneType], _ViewsTestEnv]:
    var prev = String("w2:before")
    if case .some(existing) = req.response.header("x-before"):
        prev = existing + String(">w2:before")
    req.response.set_header(String("X-Before"), prev)
    var c: EffectConstruction[MerError[NoneType], _ViewsTestEnv]
    try:
        c = req.effect_construction[NoneType, _ViewsTestEnv]()
    except mem_err:
        return req.fail[MerResponse, NoneType, _ViewsTestEnv](
            MerError[NoneType].from_memory(mem_err)
        )
    return next(req).map_with_storage[NoneType, MerResponse, _trace_after_w2](
        c, NoneType()
    )


def _stage_before_header(mut req: MerRequest):
    req.response.set_header(String("X-Staged"), String("before-hook"))


def _add_after_header(var resp: MerResponse) -> MerResponse:
    return resp^.set_header(String("X-After"), String("transformed"))


def _simple_ok_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[NoneType], _ViewsTestEnv]:
    return req.succeed[MerResponse, NoneType, _ViewsTestEnv](
        MerResponse.text(String("hello"))
    )


def _pre_cached_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[NoneType], _ViewsTestEnv]:
    var resp = MerResponse.text(String("private")).with_cache_control(
        String("private, max-age=60")
    )
    return req.succeed[MerResponse, NoneType, _ViewsTestEnv](resp^)


def _check_perm_header(
    req: MerRequest, permission: StaticString
) -> Bool:
    if case .some(granted) = req.header("x-perm"):
        return granted == String(permission)
    return False


def _owrap_add_header(
    wrapper_name: StaticString, var resp: MerResponse
) -> MerResponse:
    return resp^.set_header(String("X-Wrapped-By"), String(wrapper_name))


def _render_stamp_header(
    renderer_name: StaticString, var resp: MerResponse
) -> MerResponse:
    return resp^.set_header(String("X-Rendered-By"), String(renderer_name))


def _decorator_stamp(
    mut req: MerRequest,
    next: MerHandler[NoneType, _ViewsTestEnv],
) -> Effect[MerResponse, MerError[NoneType], _ViewsTestEnv]:
    req.response.set_header(String("X-Decorated"), String("yes"))
    return next(req)


def _predicate_require_opt_in(req: MerRequest) -> Bool:
    if case .some(v) = req.header("x-allow-pred"):
        return v == "1"
    return False


def _append_exec_order(mut req: MerRequest, token: StaticString):
    var next_val: String
    if case .some(existing) = req.response.header("x-exec-order"):
        next_val = existing + String(">") + String(token)
    else:
        next_val = String(token)
    req.response.set_header(String("X-Exec-Order"), next_val)


struct _OuterCustomDeriver(
    Copyable, ImplicitlyCopyable, MerViewDeriver, Movable
):
    def __init__(out self):
        pass

    @staticmethod
    def derive[
        Cfg: MerConfigSpec,
        ViewIdx: Int,
        E: Movable & Deinitable,
        R: HasMerRequest & Deinitable,
        inner: MerEnvHandler[E, R],
    ](mut env: R) -> Effect[MerResponse, MerError[E], R]:
        if env.has_request_state():
            _append_exec_order(env.mer_request(), "outer_deriver")
        return inner(env)


struct _InnerCustomDeriver(
    Copyable, ImplicitlyCopyable, MerViewDeriver, Movable
):
    def __init__(out self):
        pass

    @staticmethod
    def derive[
        Cfg: MerConfigSpec,
        ViewIdx: Int,
        E: Movable & Deinitable,
        R: HasMerRequest & Deinitable,
        inner: MerEnvHandler[E, R],
    ](mut env: R) -> Effect[MerResponse, MerError[E], R]:
        if env.has_request_state():
            _append_exec_order(env.mer_request(), "inner_deriver")
        return inner(env)


def _env_decorator(
    mut env: DummyTestEnv,
    next: MerEnvHandler[NoneType, DummyTestEnv],
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    _append_exec_order(env.mer_request(), "decorator")
    env.mer_request().response.set_header(String("X-Decorated"), String("env-mw"))
    return next(env)


def _env_greet_view(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    _append_exec_order(env.mer_request(), "view")
    var who = env.mer_request().matchdict_or("name", String("world"))
    return env_succeed[MerResponse, NoneType, DummyTestEnv](
        env, MerResponse.text(String("hello ") + who)
    )


# ---------------------------------------------------------------------------
# 1. `MerViewOptions`, `ViewDefaults`, and `RouteGroup`
# ---------------------------------------------------------------------------


def test_view_defaults_and_route_group() raises:
    var opts = (
        MerViewOptions(route_name=String("items"), renderer=String("json"))
        .with_permission(String("items.read"))
        .with_http_cache(300)
        .with_csrf(True)
    )
    assert_equal(opts.route_name, "items")
    assert_equal(opts.renderer, "json")
    assert_true(opts.has_http_cache())
    assert_true(opts.requires_permission())
    assert_true(opts.is_csrf_enforced())
    assert_equal(MerViewOptions().http_cache_secs, HTTP_CACHE_DISABLED)
    assert_false(MerViewOptions().has_http_cache())

    comptime ITEM_DEFAULTS = ViewDefaults[
        DefaultRoute="items",
        DefaultRenderer="json",
        DefaultPermission="items.read",
        DefaultMethodMask=ASGI_METHOD_GET,
        DefaultRequireCsrf=True,
    ]()
    comptime BASE_CFG = (
        Configurator()
        .set_security_policy[AllowAllSecurityPolicy[NoneType, DummyTestEnv]]()
        .add_route["items", "/items", ASGI_METHOD_GET]()
    )
    comptime WITH_DEFAULTS = ITEM_DEFAULTS.add_view[_ViewA](BASE_CFG)
    comptime WITH_OVERRIDE = ITEM_DEFAULTS.add_view[
        _ViewB,
        name="public",
        permission=NO_PERMISSION_REQUIRED,
        require_csrf=False,
        exempt_csrf=True,
    ](WITH_DEFAULTS).commit()

    assert_equal(WITH_OVERRIDE.route_count(), 1)
    assert_equal(WITH_OVERRIDE.view_count(), 2)
    var views_info = WITH_OVERRIDE.introspector().views()
    assert_equal(len(views_info), 2)
    assert_equal(views_info[0].route_name, "items")
    assert_equal(views_info[0].renderer, "json")
    assert_equal(views_info[0].permission, "items.read")
    assert_equal(views_info[1].view_name, "public")
    assert_equal(views_info[1].permission, String(NO_PERMISSION_REQUIRED))

    # `RouteGroup` bundling prefixed routes + default-bound views
    comptime API_GROUP = (
        RouteGroup[
            "/api/v1",
            DefaultRenderer="json",
            DefaultPermission="api.read",
            DefaultRequireCsrf=True,
        ]()
        .add_route_view[
            "item_detail", "/items/{id:\\d+}", _ViewA, ASGI_METHOD_GET
        ]()
        .add_route_view[
            "api_health",
            "/health",
            _ViewHealth,
            ASGI_METHOD_GET,
            renderer="string",
            permission=NO_PERMISSION_REQUIRED,
            require_csrf=False,
        ]()
    )
    comptime APP_CFG = (
        API_GROUP.mount_into(
            Configurator().set_security_policy[
                AllowAllSecurityPolicy[NoneType, DummyTestEnv]
            ]()
        ).commit()
    )
    assert_equal(APP_CFG.route_count(), 2)
    assert_equal(APP_CFG.view_count(), 2)

    var plan = _make_views_test_plan()
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](plan)
    var alloc = RegionAllocator(segs.asgi_payload_mem)
    var dispatcher = MerUrlDispatcher.from_config[type_of(APP_CFG)]()
    var req = MerRequest.dummy(
        String("GET"),
        String("/api/v1/items/42"),
        segs.asgi_driver_mem,
        alloc,
    )
    var m = dispatcher.dispatch_request(req)
    assert_true(m.matched)
    assert_equal(m.route_name, "item_detail")
    if case .some(id_val) = req.matchdict("id"):
        assert_equal(id_val, "42")
    else:
        assert_true(False)

    _ = req^
    _ = dispatcher^
    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 2. Zero-Vtable Higher-Order `thin` View Composition (`view_with_1/2`, `MerComposedView`)
# ---------------------------------------------------------------------------


def test_thin_higher_order_view_composition() raises:
    var plan = _make_views_test_plan()
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](plan)
    var alloc = RegionAllocator(segs.asgi_payload_mem)
    var env = _ViewsTestEnv(segs.asgi_driver_mem.try_clone())
    var policy = _ViewsFailurePolicy[NoneType]()

    # 1. `view_with_1`
    var req1 = MerRequest.dummy(
        String("GET"),
        String("/one"),
        segs.asgi_driver_mem,
        alloc,
    )
    var eff1 = view_with_1[NoneType, _ViewsTestEnv, _mw_w1, _base_trace_view](
        req1
    )
    var out1 = eff1.run(env, policy)
    assert_true(out1.is_success())
    var resp1_opt: Optional[MerResponse]
    try:
        resp1_opt = out1^.take()
    except err:
        raise Error(String(err))
    var resp1 = resp1_opt.take()
    if case .some(t1) = resp1.header("x-trace"):
        assert_equal(t1, "w1:before>inner>w1:after")
    else:
        assert_true(False)
    _ = resp1^
    _ = eff1^
    _ = req1^

    # 2. `view_with_2` & `ComposedView1` / `ComposedView2`: W1 outermost -> W2 inner -> base view
    var req2 = MerRequest.dummy(
        String("GET"),
        String("/two"),
        segs.asgi_driver_mem,
        alloc,
    )
    var eff2 = view_with_2[
        NoneType, _ViewsTestEnv, _mw_w1, _mw_w2, _base_trace_view
    ](req2)
    var out2 = eff2.run(env, policy)
    assert_true(out2.is_success())
    var resp2_opt: Optional[MerResponse]
    try:
        resp2_opt = out2^.take()
    except err:
        raise Error(String(err))
    var resp2 = resp2_opt.take()
    if case .some(t2) = resp2.header("x-trace"):
        assert_equal(t2, "w1:before>w2:before>inner>w2:after>w1:after")
    else:
        assert_true(False)
    _ = resp2^
    _ = eff2^
    _ = req2^

    var req2b = MerRequest.dummy(
        String("GET"),
        String("/two-struct"),
        segs.asgi_driver_mem,
        alloc,
    )
    var eff2b = ComposedView2[
        NoneType, _ViewsTestEnv, _mw_w1, _mw_w2, _base_trace_view
    ].call(req2b)
    var out2b = eff2b.run(env, policy)
    assert_true(out2b.is_success())
    var resp2b_opt: Optional[MerResponse]
    try:
        resp2b_opt = out2b^.take()
    except err:
        raise Error(String(err))
    var resp2b = resp2b_opt.take()
    if case .some(t2b) = resp2b.header("x-trace"):
        assert_equal(t2b, "w1:before>w2:before>inner>w2:after>w1:after")
    else:
        assert_true(False)
    _ = resp2b^
    _ = eff2b^
    _ = req2b^

    var req1b = MerRequest.dummy(
        String("GET"),
        String("/one-struct"),
        segs.asgi_driver_mem,
        alloc,
    )
    var eff1b = ComposedView1[
        NoneType, _ViewsTestEnv, _mw_w1, _base_trace_view
    ].call(req1b)
    var out1b = eff1b.run(env, policy)
    assert_true(out1b.is_success())
    _ = out1b^
    _ = eff1b^
    _ = req1b^

    # 3. `pipe_views` / `MerComposedView` + `before` + `merge_draft` + `after`
    comptime PIPED = (
        pipe_views[NoneType, _ViewsTestEnv, _simple_ok_view]()
        .merge_draft()
        .before[_stage_before_header]()
        .after[_add_after_header]()
    )
    var req3 = MerRequest.dummy(
        String("GET"),
        String("/pipe"),
        segs.asgi_driver_mem,
        alloc,
    )
    var eff3 = PIPED.call(req3)
    var out3 = eff3.run(env, policy)
    assert_true(out3.is_success())
    var resp3_opt: Optional[MerResponse]
    try:
        resp3_opt = out3^.take()
    except err:
        raise Error(String(err))
    var resp3 = resp3_opt.take()
    if case .some(st) = resp3.header("x-staged"):
        assert_equal(st, "before-hook")
    else:
        assert_true(False)
    if case .some(af) = resp3.header("x-after"):
        assert_equal(af, "transformed")
    else:
        assert_true(False)
    _ = resp3^
    _ = eff3^
    _ = req3^

    _ = env^
    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 3. Pyramid Bitmask Predicate Ordering & Built-In View Predicates
# ---------------------------------------------------------------------------


def test_predicate_bitmask_weights_and_predicates() raises:
    assert_equal(MAX_PREDICATE_ORDER, 1 << 30)

    # 0 predicates -> MAX_PREDICATE_ORDER (sorts LAST)
    assert_equal(compute_predicate_score(UInt32(0)), 0)
    assert_equal(compute_predicate_order(0, 0), MAX_PREDICATE_ORDER)
    assert_equal(
        compute_predicate_order_from_mask(UInt32(0)), MAX_PREDICATE_ORDER
    )

    # 1 predicate: higher bit has higher score -> strictly smaller order (sorts earlier, no ties!)
    var m_route = predicate_bit_mask(PRED_BIT_ROUTE)
    var m_method = predicate_bit_mask(PRED_BIT_METHOD)
    var m_accept = predicate_bit_mask(PRED_BIT_ACCEPT)
    var o_route = compute_predicate_order_from_mask(m_route)
    var o_method = compute_predicate_order_from_mask(m_method)
    var o_accept = compute_predicate_order_from_mask(m_accept)
    assert_true(o_accept < o_method)
    assert_true(o_method < o_route)
    assert_true(o_route < MAX_PREDICATE_ORDER)

    # 2 predicates strictly beat ANY single predicate; 3 predicates strictly beat 2
    var o_two = compute_predicate_order_from_mask(m_route | m_method)
    var o_three = compute_predicate_order_from_mask(
        m_route | m_method | m_accept
    )
    assert_true(o_three < o_two)
    assert_true(o_two < o_accept)

    # Built-in view predicates evaluation
    var plan = _make_views_test_plan()
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](plan)
    var alloc = RegionAllocator(segs.asgi_payload_mem)

    var req = MerRequest.dummy(
        String("HEAD"),
        String("/docs/guide"),
        segs.asgi_driver_mem,
        alloc,
        query_string=String("mode=edit&flag=1"),
    )
    req.set_dummy_header(String("Accept"), String("application/json"))
    req.set_dummy_header(
        String("Content-Type"), String("application/json; charset=utf-8")
    )
    req.set_dummy_header(String("X-Requested-With"), String("XMLHttpRequest"))
    req.set_dummy_header(String("X-Tenant"), String("acme"))
    req.traversed.append(String("docs"))
    req.traversed.append(String("guide"))

    assert_true(AlwaysTrueViewPredicate().matches(req))
    assert_true(RequestMethodViewPredicate(ASGI_METHOD_GET).matches(req))
    assert_false(RequestMethodViewPredicate(ASGI_METHOD_POST).matches(req))
    assert_true(AcceptViewPredicate(String("application/json")).matches(req))
    assert_false(AcceptViewPredicate(String("text/html")).matches(req))
    assert_true(
        ContentTypeViewPredicate(String("application/json")).matches(req)
    )
    assert_false(ContentTypeViewPredicate(String("text/plain")).matches(req))
    assert_true(
        HeaderViewPredicate(String("x-tenant"), String("acme")).matches(req)
    )
    assert_false(
        HeaderViewPredicate(String("x-tenant"), String("other")).matches(req)
    )
    assert_true(ParamViewPredicate(String("mode"), String("edit")).matches(req))
    assert_false(
        ParamViewPredicate(String("mode"), String("view")).matches(req)
    )
    assert_true(XhrViewPredicate(True).matches(req))
    assert_false(XhrViewPredicate(False).matches(req))
    assert_true(ContainmentViewPredicate(String("docs")).matches(req))
    assert_true(ContainmentViewPredicate(String("/docs")).matches(req))
    assert_false(ContainmentViewPredicate(String("admin")).matches(req))
    assert_true(PhysicalPathViewPredicate(String("/docs/guide")).matches(req))
    assert_false(PhysicalPathViewPredicate(String("/docs")).matches(req))

    var not_post = not_view_predicate(
        RequestMethodViewPredicate(ASGI_METHOD_POST)
    )
    assert_true(not_post.matches(req))
    assert_true(_contains(not_post.phash_key(), "!request_method:"))

    var combined = and_view_predicate(
        XhrViewPredicate(True),
        HeaderViewPredicate(String("x-tenant"), String("acme")),
    )
    assert_true(combined.matches(req))
    assert_equal(
        combined.bitmask(),
        predicate_bit_mask(PRED_BIT_XHR) | predicate_bit_mask(PRED_BIT_HEADER),
    )

    _ = req^
    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 4. `MerMultiView` Specificity, `405 Allow`, `406 Not Acceptable` & `Accept`
# ---------------------------------------------------------------------------


def test_multiview_specificity_405_406_and_accept_negotiation() raises:
    var plan = _make_views_test_plan()
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](plan)
    var alloc = RegionAllocator(segs.asgi_payload_mem)

    # 1. Specificity ordering: less-specific registered FIRST, more-specific SECOND
    var mv_spec = MerMultiView()
    var order_generic = compute_predicate_order_from_mask(UInt32(0))
    var order_specific = compute_predicate_order_from_mask(
        predicate_bit_mask(PRED_BIT_ROUTE) | predicate_bit_mask(PRED_BIT_METHOD)
    )
    mv_spec.add_candidate(
        view_id=100,
        route_name=String(""),
        context_kind=String("*"),
        view_name=String(""),
        method_mask=ASGI_METHOD_GET,
        predicate_order=order_generic,
    )
    mv_spec.add_candidate(
        view_id=200,
        route_name=String("orders"),
        context_kind=String("Order"),
        view_name=String(""),
        method_mask=ASGI_METHOD_GET,
        predicate_order=order_specific,
    )
    mv_spec.add_candidate(
        view_id=201,
        route_name=String("orders"),
        context_kind=String("Order"),
        view_name=String(""),
        method_mask=ASGI_METHOD_POST,
        predicate_order=order_specific,
    )

    var req_get = MerRequest.dummy(
        String("GET"),
        String("/orders"),
        segs.asgi_driver_mem,
        alloc,
    )
    var sel_spec = mv_spec.select_view(
        req_get, String("orders"), String("Order"), String("")
    )
    assert_true(sel_spec.matched)
    assert_equal(sel_spec.view_id, 200)
    assert_equal(sel_spec.status_code, UInt16(200))

    # 2. `405 Method Not Allowed` with exact aggregated `Allow` header (`GET, HEAD, POST`)
    var req_del = MerRequest.dummy(
        String("DELETE"),
        String("/orders"),
        segs.asgi_driver_mem,
        alloc,
    )
    var sel_405 = mv_spec.select_view(
        req_del, String("orders"), String("Order"), String("")
    )
    assert_false(sel_405.matched)
    assert_equal(sel_405.status_code, UInt16(405))
    assert_equal(sel_405.allow_header(), "GET, HEAD, POST")

    # 3. `HEAD` falls back to `GET` candidate cleanly
    var req_head = MerRequest.dummy(
        String("HEAD"),
        String("/orders"),
        segs.asgi_driver_mem,
        alloc,
    )
    var sel_head = mv_spec.select_view(
        req_head, String("orders"), String("Order"), String("")
    )
    assert_true(sel_head.matched)
    assert_equal(sel_head.view_id, 200)

    # 4. `Accept` content negotiation via Phase 0A `asgi.negotiation` + `406 Not Acceptable`
    var mv_accept = MerMultiView()
    var order_accept = compute_predicate_order_from_mask(
        predicate_bit_mask(PRED_BIT_ROUTE) | predicate_bit_mask(PRED_BIT_ACCEPT)
    )
    mv_accept.add_candidate(
        view_id=10,
        route_name=String("doc"),
        context_kind=String("*"),
        view_name=String(""),
        method_mask=ASGI_METHOD_GET,
        accept=String("text/html"),
        predicate_order=order_accept,
    )
    mv_accept.add_candidate(
        view_id=20,
        route_name=String("doc"),
        context_kind=String("*"),
        view_name=String(""),
        method_mask=ASGI_METHOD_GET,
        accept=String("application/json"),
        predicate_order=order_accept,
    )

    # q-value prefers JSON over HTML
    var req_json = MerRequest.dummy(
        String("GET"),
        String("/doc"),
        segs.asgi_driver_mem,
        alloc,
    )
    req_json.set_dummy_header(
        String("Accept"), String("text/html;q=0.4, application/json;q=0.9")
    )
    var sel_json = mv_accept.select_view(
        req_json, String("doc"), String("Doc"), String("")
    )
    assert_true(sel_json.matched)
    assert_equal(sel_json.view_id, 20)
    assert_equal(sel_json.selected_media_type, "application/json")

    # q-value prefers HTML over JSON
    var req_html = MerRequest.dummy(
        String("GET"),
        String("/doc"),
        segs.asgi_driver_mem,
        alloc,
    )
    req_html.set_dummy_header(
        String("Accept"), String("text/html;q=0.9, application/json;q=0.4")
    )
    var sel_html = mv_accept.select_view(
        req_html, String("doc"), String("Doc"), String("")
    )
    assert_true(sel_html.matched)
    assert_equal(sel_html.view_id, 10)
    assert_equal(sel_html.selected_media_type, "text/html")

    # Unacceptable media type -> `406 Not Acceptable`
    var req_xml = MerRequest.dummy(
        String("GET"),
        String("/doc"),
        segs.asgi_driver_mem,
        alloc,
    )
    req_xml.set_dummy_header(String("Accept"), String("application/xml"))
    var sel_406 = mv_accept.select_view(
        req_xml, String("doc"), String("Doc"), String("")
    )
    assert_false(sel_406.matched)
    assert_equal(sel_406.status_code, UInt16(406))

    # Adding a wildcard fallback (`accept=""`) handles `application/xml` gracefully
    mv_accept.add_candidate(
        view_id=30,
        route_name=String("doc"),
        context_kind=String("*"),
        view_name=String(""),
        method_mask=ASGI_METHOD_GET,
        accept=String(""),
        predicate_order=MAX_PREDICATE_ORDER,
    )
    var sel_fb = mv_accept.select_view(
        req_xml, String("doc"), String("Doc"), String("")
    )
    assert_true(sel_fb.matched)
    assert_equal(sel_fb.view_id, 30)
    assert_equal(sel_fb.selected_media_type, "")

    _ = req_get^
    _ = req_del^
    _ = req_head^
    _ = req_json^
    _ = req_html^
    _ = req_xml^
    _ = mv_spec^
    _ = mv_accept^
    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 5. View Derivers (`secured`, `csrf`, `http_cache`, and full `apply_view_derivers`)
# ---------------------------------------------------------------------------


def test_view_derivers_secured_csrf_http_cache() raises:
    assert_equal(
        format_http_date_utc(Int64(0)), "Thu, 01 Jan 1970 00:00:00 GMT"
    )
    assert_equal(
        format_http_date_utc(Int64(1445412480)),
        "Wed, 21 Oct 2015 07:28:00 GMT",
    )

    var plan = _make_views_test_plan()
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](plan)
    var alloc = RegionAllocator(segs.asgi_payload_mem)
    var env = _ViewsTestEnv(segs.asgi_driver_mem.try_clone())
    var policy = _ViewsFailurePolicy[NoneType]()

    # 1. `secured_view_deriver`: NO_PERMISSION_REQUIRED bypasses even deny-all checker
    var req_open = MerRequest.dummy(
        String("GET"),
        String("/open"),
        segs.asgi_driver_mem,
        alloc,
    )
    var eff_open = secured_view_deriver[
        NoneType,
        _ViewsTestEnv,
        NO_PERMISSION_REQUIRED,
        deny_all_permission,
        _simple_ok_view,
    ](req_open)
    var out_open = eff_open.run(env, policy)
    assert_true(out_open.is_success())
    _ = out_open^
    _ = eff_open^

    # Permission denied -> `MerError.is_forbidden()`
    var eff_denied = secured_view_deriver[
        NoneType,
        _ViewsTestEnv,
        "orders.write",
        _check_perm_header,
        _simple_ok_view,
    ](req_open)
    var out_denied = eff_denied.run(env, policy)
    assert_true(out_denied.is_failure())
    var got_forbidden = False
    try:
        var r = out_denied^.take()
        _ = r^
    except mer_err:
        assert_true(mer_err.is_forbidden())
        got_forbidden = True
    assert_true(got_forbidden)
    _ = eff_denied^

    # Permission granted -> succeeds
    req_open.set_dummy_header(String("X-Perm"), String("orders.write"))
    var eff_allowed = secured_view_deriver[
        NoneType,
        _ViewsTestEnv,
        "orders.write",
        _check_perm_header,
        _simple_ok_view,
    ](req_open)
    var out_allowed = eff_allowed.run(env, policy)
    assert_true(out_allowed.is_success())
    _ = out_allowed^
    _ = eff_allowed^
    _ = req_open^

    # 2. `csrf_view_deriver`: safe GET passes without token; unsafe POST fails without token
    var req_get = MerRequest.dummy(
        String("GET"),
        String("/submit"),
        segs.asgi_driver_mem,
        alloc,
    )
    var eff_csrf_get = csrf_view_deriver[
        NoneType,
        _ViewsTestEnv,
        True,
        False,
        default_csrf_header_check,
        _simple_ok_view,
    ](req_get)
    var out_csrf_get = eff_csrf_get.run(env, policy)
    assert_true(out_csrf_get.is_success())
    _ = out_csrf_get^
    _ = eff_csrf_get^
    _ = req_get^

    var req_post = MerRequest.dummy(
        String("POST"),
        String("/submit"),
        segs.asgi_driver_mem,
        alloc,
    )
    var eff_csrf_fail = csrf_view_deriver[
        NoneType,
        _ViewsTestEnv,
        True,
        False,
        default_csrf_header_check,
        _simple_ok_view,
    ](req_post)
    var out_csrf_fail = eff_csrf_fail.run(env, policy)
    assert_true(out_csrf_fail.is_failure())
    var got_csrf = False
    try:
        var r = out_csrf_fail^.take()
        _ = r^
    except mer_err:
        assert_true(mer_err.is_csrf())
        got_csrf = True
    assert_true(got_csrf)
    _ = eff_csrf_fail^

    # Exempt CSRF bypasses even on POST without token
    var eff_csrf_exempt = csrf_view_deriver[
        NoneType,
        _ViewsTestEnv,
        True,
        True,
        default_csrf_header_check,
        _simple_ok_view,
    ](req_post)
    var out_csrf_exempt = eff_csrf_exempt.run(env, policy)
    assert_true(out_csrf_exempt.is_success())
    _ = out_csrf_exempt^
    _ = eff_csrf_exempt^

    # POST with valid `X-CSRF-Token` succeeds
    req_post.set_dummy_header(String("X-CSRF-Token"), String("tok-123"))
    var eff_csrf_ok = csrf_view_deriver[
        NoneType,
        _ViewsTestEnv,
        True,
        False,
        default_csrf_header_check,
        _simple_ok_view,
    ](req_post)
    var out_csrf_ok = eff_csrf_ok.run(env, policy)
    assert_true(out_csrf_ok.is_success())
    _ = out_csrf_ok^
    _ = eff_csrf_ok^
    _ = req_post^

    # 3. `http_cache_view_deriver`: >0 stamps max-age + Expires, ==0 stamps no-cache, preserves existing
    var req_cache = MerRequest.dummy(
        String("GET"),
        String("/cached"),
        segs.asgi_driver_mem,
        alloc,
    )
    var eff_c300 = http_cache_view_deriver_at[
        NoneType, _ViewsTestEnv, 300, Int64(1445412180), _simple_ok_view
    ](req_cache)
    var out_c300 = eff_c300.run(env, policy)
    assert_true(out_c300.is_success())
    var r300_opt: Optional[MerResponse]
    try:
        r300_opt = out_c300^.take()
    except err:
        raise Error(String(err))
    var r300 = r300_opt.take()
    assert_equal(r300.cache_control, "max-age=300")
    if case .some(exp) = r300.header("expires"):
        assert_equal(exp, "Wed, 21 Oct 2015 07:28:00 GMT")
    else:
        assert_true(False)
    _ = r300^
    _ = eff_c300^

    var eff_c0 = http_cache_view_deriver[
        NoneType, _ViewsTestEnv, 0, _simple_ok_view
    ](req_cache)
    var out_c0 = eff_c0.run(env, policy)
    assert_true(out_c0.is_success())
    var r0_opt: Optional[MerResponse]
    try:
        r0_opt = out_c0^.take()
    except err:
        raise Error(String(err))
    var r0 = r0_opt.take()
    assert_equal(r0.cache_control, "no-cache, no-store, must-revalidate")
    _ = r0^
    _ = eff_c0^

    # Existing Cache-Control is NOT overwritten
    var eff_preserve = http_cache_view_deriver[
        NoneType, _ViewsTestEnv, 300, _pre_cached_view
    ](req_cache)
    var out_preserve = eff_preserve.run(env, policy)
    assert_true(out_preserve.is_success())
    var rp_opt: Optional[MerResponse]
    try:
        rp_opt = out_preserve^.take()
    except err:
        raise Error(String(err))
    var rp = rp_opt.take()
    assert_equal(rp.cache_control, "private, max-age=60")
    assert_false(rp.has_header("expires"))
    _ = rp^
    _ = eff_preserve^
    _ = req_cache^

    # 4. Complete `apply_view_derivers` chain
    comptime FULL_CTX = DeriverContext(
        permission="orders.write",
        require_csrf=True,
        exempt_csrf=False,
        http_cache_secs=120,
        renderer_name="json",
        wrapper_name="layout",
    )
    var req_full = MerRequest.dummy(
        String("POST"),
        String("/orders"),
        segs.asgi_driver_mem,
        alloc,
    )
    req_full.set_dummy_header(String("X-Allow-Pred"), String("1"))
    req_full.set_dummy_header(String("X-Perm"), String("orders.write"))
    req_full.set_dummy_header(String("X-CSRF-Token"), String("valid-token"))
    var eff_full = apply_view_derivers[
        NoneType,
        _ViewsTestEnv,
        FULL_CTX,
        _simple_ok_view,
        CheckPermission=_check_perm_header,
        CheckCsrf=default_csrf_header_check,
        PredicateEnabled=True,
        CheckPredicate=_predicate_require_opt_in,
        WrapFn=_owrap_add_header,
        HasDecorator=True,
        Decorator=_decorator_stamp,
        RenderFn=_render_stamp_header,
    ](req_full)
    var out_full = eff_full.run(env, policy)
    assert_true(out_full.is_success())
    var rfull_opt: Optional[MerResponse]
    try:
        rfull_opt = out_full^.take()
    except err:
        raise Error(String(err))
    var rfull = rfull_opt.take()
    assert_equal(rfull.cache_control, "max-age=120")
    if case .some(wb) = rfull.header("x-wrapped-by"):
        assert_equal(wb, "layout")
    else:
        assert_true(False)
    if case .some(rb) = rfull.header("x-rendered-by"):
        assert_equal(rb, "json")
    else:
        assert_true(False)
    if case .some(dec) = rfull.header("x-decorated"):
        assert_equal(dec, "yes")
    else:
        assert_true(False)
    _ = rfull^
    _ = eff_full^
    _ = req_full^

    _ = env^
    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 6. `MerExceptionDispatcher` (`append_slash=True`, Custom Views, RFC 9457)
# ---------------------------------------------------------------------------


def test_exception_dispatcher_append_slash_and_custom_views() raises:
    comptime ROUTES_CFG = (
        Configurator()
        .add_route["docs_index", "/docs/", ASGI_METHOD_GET]()
        .add_route["items_list", "/items/", ASGI_METHOD_GET]()
        .commit()
    )
    var plan = _make_views_test_plan()
    var (segs, sealed) = carve_mer_segments[MER_EXT_NONE](plan)
    var alloc = RegionAllocator(segs.asgi_payload_mem)
    var url_disp = MerUrlDispatcher.from_config[type_of(ROUTES_CFG)]()

    # 1. `append_slash=True` on 404 NotFound redirects with `301` preserving query string
    var exc_disp = MerExceptionDispatcher()
    exc_disp.add_exception_view(MerExceptionViewEntry.catch_all(handler_id=900))
    exc_disp.add_exception_view(MerExceptionViewEntry.http_4xx(handler_id=400))
    exc_disp.add_exception_view(MerExceptionViewEntry.http_5xx(handler_id=500))
    exc_disp.add_notfound_view(handler_id=404, append_slash=True)
    exc_disp.add_forbidden_view(handler_id=403)
    exc_disp.add_exception_view(
        MerExceptionViewEntry.for_status(
            handler_id=422, status_code=UInt16(422)
        )
    )
    exc_disp.add_exception_view(MerExceptionViewEntry.domain(handler_id=700))

    var req_noslash = MerRequest.dummy(
        String("GET"),
        String("/docs"),
        segs.asgi_driver_mem,
        alloc,
        query_string=String("tab=api&v=2"),
    )
    var (m_redir, resp_redir_opt) = exc_disp.resolve_exception_response(
        MerError[Int].not_found(String("no route")),
        req_noslash,
        url_disp,
        4096,
    )
    assert_true(m_redir.matched)
    assert_true(m_redir.is_append_slash_redirect())
    if case .some(ref loc) = m_redir.append_slash_redirect:
        assert_equal(loc, "/docs/?tab=api&v=2")
    else:
        assert_true(False)
    assert_true(Bool(resp_redir_opt))
    var resp_redir = resp_redir_opt.take()
    assert_equal(resp_redir.status_code, UInt16(301))
    assert_equal(resp_redir.location, "/docs/?tab=api&v=2")
    _ = resp_redir^
    _ = req_noslash^

    # Path already ending in `/` does NOT redirect; invokes custom 404 handler
    var req_slash = MerRequest.dummy(
        String("GET"),
        String("/unknown/"),
        segs.asgi_driver_mem,
        alloc,
    )
    var m_404 = exc_disp.match_exception(
        MerError[Int].not_found(), req_slash, url_disp
    )
    assert_true(m_404.matched)
    assert_false(m_404.is_append_slash_redirect())
    assert_equal(m_404.handler_id, 404)

    # Non-matching path without trailing slash also falls through to custom 404 handler
    var req_missing = MerRequest.dummy(
        String("GET"),
        String("/nowhere"),
        segs.asgi_driver_mem,
        alloc,
    )
    var m_404_miss = exc_disp.match_exception(
        MerError[Int].not_found(), req_missing, url_disp
    )
    assert_true(m_404_miss.matched)
    assert_false(m_404_miss.is_append_slash_redirect())
    assert_equal(m_404_miss.handler_id, 404)

    # 2. Exception specificity ranking: status_code (422) > notfound/forbidden/domain > 4xx/5xx > any
    var m_403 = exc_disp.match_exception(
        MerError[Int].forbidden(String("no access")), req_slash, url_disp
    )
    assert_equal(m_403.handler_id, 403)

    var m_422 = exc_disp.match_exception(
        MerError[Int].http(HttpError.unprocessable_entity(String("bad field"))),
        req_slash,
        url_disp,
    )
    assert_equal(m_422.handler_id, 422)

    var m_409 = exc_disp.match_exception(
        MerError[Int].http(HttpError.conflict(String("dup"))),
        req_slash,
        url_disp,
    )
    assert_equal(m_409.handler_id, 400)

    var m_500 = exc_disp.match_exception(
        MerError[Int].http(HttpError.internal_server_error(String("boom"))),
        req_slash,
        url_disp,
    )
    assert_equal(m_500.handler_id, 500)

    var m_dom = exc_disp.match_exception(
        MerError[Int].domain(77), req_slash, url_disp
    )
    assert_equal(m_dom.handler_id, 700)

    # Exact `status_code=404` outranks `EXC_MATCH_NOT_FOUND`
    exc_disp.add_exception_view(
        MerExceptionViewEntry.for_status(
            handler_id=4040, status_code=UInt16(404)
        )
    )
    var m_404_exact = exc_disp.match_exception(
        MerError[Int].not_found(), req_slash, url_disp
    )
    assert_equal(m_404_exact.handler_id, 4040)

    # 3. `default_exception_response`: RFC 9457 `application/problem+json` vs plain-text
    var req_prob = MerRequest.dummy(
        String("GET"),
        String("/missing"),
        segs.asgi_driver_mem,
        alloc,
    )
    req_prob.set_dummy_header(
        String("Accept"), String("application/problem+json")
    )
    var prob_resp = default_exception_response(
        MerError[NoneType].http(HttpError.not_found(String("order missing"))),
        req_prob,
        4096,
    )
    assert_equal(prob_resp.status_code, UInt16(404))
    assert_equal(prob_resp.content_type, String(PROBLEM_JSON_CONTENT_TYPE))
    assert_true(Bool(prob_resp.body_bytes))
    var prob_bytes = prob_resp.body_bytes.take()
    var prob_str = prob_bytes.to_utf8_string()
    assert_true(_contains(prob_str, '"status":404'))
    assert_true(_contains(prob_str, '"title":"Not Found"'))
    assert_true(_contains(prob_str, '"detail":"order missing"'))
    _ = prob_bytes^
    _ = prob_resp^
    _ = req_prob^

    # Plain-text fallback when client does not prefer JSON/problem+json
    var req_txt = MerRequest.dummy(
        String("GET"),
        String("/missing"),
        segs.asgi_driver_mem,
        alloc,
    )
    req_txt.set_dummy_header(String("Accept"), String("text/plain"))
    var txt_resp = default_exception_response(
        MerError[NoneType].http(HttpError.not_found(String("plain missing"))),
        req_txt,
        4096,
    )
    assert_equal(txt_resp.status_code, UInt16(404))
    assert_equal(txt_resp.content_type, String(MER_CT_TEXT_PLAIN))
    assert_equal(txt_resp.body_text, "plain missing")
    _ = txt_resp^
    _ = req_txt^

    _ = req_slash^
    _ = req_missing^
    _ = exc_disp^
    _ = url_disp^
    _ = alloc^
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 7. Addendum 5: `add_view` (`http_cache`, `DecoratorType`, `MerEnvHandler`)
#    & Comptime-Ordered Custom `MerViewDeriver` Dispatch
# ---------------------------------------------------------------------------


def test_add_view_http_cache_decorator_derivers_and_env_handler() raises:
    # Register `inner_custom` before `outer_custom` to verify comptime topological sort.
    comptime CFG = (
        Configurator()
        .add_view_deriver[
            "inner_custom",
            _InnerCustomDeriver,
            under=DERIVER_DECORATED,
            over=DERIVER_RENDERED,
        ]()
        .add_view_deriver[
            "outer_custom",
            _OuterCustomDeriver,
            under=DERIVER_HTTP_CACHED,
            over=DERIVER_DECORATED,
        ]()
        .add_route["greet", "/greet/{name}", ASGI_METHOD_GET]()
        .add_view[
            _env_greet_view,
            route="greet",
            http_cache=180,
            DecoratorType=DecoratorBinding[
                NoneType, DummyTestEnv, _env_decorator
            ],
        ]()
        .commit()
    )
    comptime Intro = type_of(CFG).Introspector
    assert_equal(Intro.deriver_count(), 2)
    var derivers = Intro.sorted_deriver_names()
    assert_equal(len(derivers), 2)
    assert_equal(derivers[0], "outer_custom")
    assert_equal(derivers[1], "inner_custom")

    var mem = MerDummyMemory(
        control_slots=64,
        control_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
    )
    var req = MerRequest.dummy(
        String("GET"),
        String("/greet/Ada"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env = mem.make_env(max_render_bytes=4096, max_problem_bytes=4096)
    var prev = env.attach_request(req^)
    _ = prev^

    var c = env_effect_construction[NoneType, DummyTestEnv](env)
    var eff = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](
        c,
        dispatch_configured_pipeline[
            type_of(CFG), NoneType, DummyTestEnv, 4096, 4096
        ](env),
    )
    var out = run_test_effect(eff^, env^)
    assert_true(out.is_success())
    var resp_opt: Optional[MerResponse]
    try:
        resp_opt = out^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp = resp_opt.take()
    assert_equal(resp.status_code, UInt16(200))
    assert_equal(resp.body_text, "hello Ada")
    assert_equal(resp.cache_control, "max-age=180")
    if case .some(dec) = resp.header("x-decorated"):
        assert_equal(dec, "env-mw")
    else:
        assert_true(False)
    if case .some(order) = resp.header("x-exec-order"):
        assert_equal(order, "outer_deriver>decorator>inner_deriver>view")
    else:
        assert_true(False)
    _ = resp^
    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


def main() raises:
    test_view_defaults_and_route_group()
    test_thin_higher_order_view_composition()
    test_predicate_bitmask_weights_and_predicates()
    test_multiview_specificity_405_406_and_accept_negotiation()
    test_view_derivers_secured_csrf_http_cache()
    test_exception_dispatcher_append_slash_and_custom_views()
    test_add_view_http_cache_decorator_derivers_and_env_handler()
    print("test_mer_views: ALL PASSED")
