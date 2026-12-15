"""Phase E5 positive unit & runtime tests for `@mpkgs/mer` ergonomics, `comptime` callable
binding, auto-dispatch pipeline, `ProbedRustFloors`, unified feature-gated `ServerLimits`,
6-bridge demand-to-budget resolution, and `make_server` strict validation.

Links against the deduplicated 6-crate Rust staticlib bundle and real `.a`-probed
`mer_rust_floors.ProbedRustFloors`, verifying zero silent clamps and 0 leaked bytes.
"""

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from effect import Effect, PreparedMemory, RegionAllocator, RunCancellation
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiTokioRuntime, TokioSleepingClock, query_rust_demand
from effect_tracing import TRACING_SPAN_LEVEL_INFO
from mer import (
    ANY,
    BeforeRenderEvent,
    CONNECT,
    CacheLimits,
    Configurator,
    CoreEnv,
    DELETE,
    EVENT_BEFORE_RENDER,
    GET,
    HEAD,
    IdentityLimits,
    KB,
    MB,
    MER_BODY_BYTES,
    MER_BODY_TEXT,
    MER_EXT_NONE,
    MerBudgetError,
    MerError,
    MerHandler,
    MerRenderGlobals,
    MerRenderer,
    MerRequest,
    MerResolvedPlan,
    MerResponse,
    MerSegments,
    MerServices,
    Method,
    OPTIONS,
    OtelLimits,
    PATCH,
    POST,
    PUT,
    RenderedSyncView,
    Request,
    Response,
    ServerLimits,
    SqlLimits,
    TRACE,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TracingLimits,
    WebSecurityLimits,
    WsLimits,
    build_configured_subscribers,
    carve_mer_segments,
    check_mer_zero_leaks,
    dispatch_configured_pipeline,
    make_server,
    mer_identity,
    mer_otel,
    mer_output_cache,
    mer_sql,
    mer_tracing,
    mer_web_security,
    required_root_bytes,
    server_limits,
)
from mer.config import ext_active_segment_count
from mer.config._native_floors import _NativeFloors
from mer.http import MER_CT_TEXT_PLAIN
from mer.renderers import render_string_response
from mer.testing import (
    DummyRequest,
    MerDummyMemory,
    expect_exit_ok,
    run_test_effect_exit,
)


# ---------------------------------------------------------------------------
# Internal Pure Helpers & Bound Callable Fixtures (All Prefixed with `_`)
# ---------------------------------------------------------------------------


def _is_pow2_positive(value: Int) -> Bool:
    return value >= 1 and (value & (value - 1)) == 0


def _response_body_str(resp: MerResponse) -> String:
    if case .some(ref body) = resp.body_bytes:
        return body.to_utf8_string()
    return resp.body_text.copy()


def _header_eq(resp: MerResponse, name: StaticString, expected: String) -> Bool:
    var maybe = resp.header(name)
    if case .some(ref val) = maybe:
        return val == expected
    return False


def _accepts_core_mer_request(req: MerRequest[CoreEnv]) -> String:
    return req.path()


def _erg_sync_read_view(req: Request) -> Response:
    _ = req
    return Response("sync-read-ok")


def _erg_sync_mut_view(mut req: Request) -> Response:
    req.response.set_header(String("X-Mut-Draft"), String("staged"))
    return Response(String("sync-mut:") + req.path()).merge_draft(req.response)


def _erg_string_view(req: Request) -> String:
    return String("Hello, ") + req.matchdict_or("name", String("world")) + "!"


def _erg_effect_view(
    mut req: Request,
) -> Effect[Response, MerError[NoneType], CoreEnv]:
    var resp = Response(
        String("effect-ok:") + req.matchdict_or("id", String("0"))
    )
    return req.succeed[Response, NoneType](resp^)


def _erg_hello_dir_view(req: Request) -> Response:
    _ = req
    return Response("hello-dir-ok")


def _erg_forbidden_trigger_view(
    mut req: Request,
) -> Effect[Response, MerError[NoneType], CoreEnv]:
    return req.fail[Response, NoneType](
        MerError[NoneType].forbidden(String("restricted resource"))
    )


def _erg_notfound_view(req: Request) -> Response:
    return Response(String("custom-404:") + req.path(), status_code=UInt16(404))


def _erg_forbidden_view(req: Request) -> Response:
    return Response(String("custom-403:") + req.path(), status_code=UInt16(403))


def _erg_stamp_auto_tween(
    _unused: NoneType, var resp: MerResponse
) -> MerResponse:
    return resp^.set_header(String("X-Auto-Tween"), String("ok"))


def _erg_auto_tween(
    mut req: Request,
    next: MerHandler[NoneType, CoreEnv],
) -> Effect[Response, MerError[NoneType], CoreEnv]:
    var eff = next(req)
    try:
        var c = req.effect_construction[NoneType]()
        return eff^.map_with_storage[
            NoneType, MerResponse, _erg_stamp_auto_tween
        ](c, NoneType())
    except mem_err:
        _ = eff^
        return req.fail[MerResponse, NoneType](
            MerError[NoneType].from_memory(mem_err)
        )


def _erg_before_render(mut ev: BeforeRenderEvent):
    ev.set(String("banner_prefix"), String("[BEFORE-RENDER]"))


struct _ErgBannerRenderer(
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerRenderer,
    Movable,
    UnsafeAuditedCapture,
):
    comptime RendererName: StaticString = StaticString("erg_banner")
    comptime Value = String

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def default_content_type(self) -> StaticString:
        return MER_CT_TEXT_PLAIN

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        var prefix = String("[MISSING]")
        if case .some(ref found) = globals.get(String("banner_prefix")):
            prefix = found.copy()
        return render_string_response(
            prefix + String(":") + value,
            alloc,
            max_bytes,
            content_type=MER_CT_TEXT_PLAIN,
            status_code=UInt16(200),
        )


def _erg_banner_view(mut req: Request) -> String:
    return String("rendered:") + req.path()


struct _ErgWsMarker:
    pass


comptime _MINIMAL_CFG = (
    Configurator()
    .add_route["home", "/", GET]()
    .add_view[_erg_sync_read_view, route="home"]()
    .commit()
)

comptime _ERG_APP_CFG = (
    Configurator()
    .add_renderer["erg_banner", _ErgBannerRenderer]()
    .add_tween[
        "auto_tag", _erg_auto_tween, under=TWEEN_INGRESS, over=TWEEN_EXCVIEW
    ]()
    .add_subscriber[EVENT_BEFORE_RENDER, _erg_before_render]()
    .add_route["sync_read", "/sync-read", GET]()
    .add_route["sync_mut", "/sync-mut", GET]()
    .add_route["greet", "/greet/{name}", GET]()
    .add_route["effect_item", "/items/{id}", GET]()
    .add_route["hello_dir", "/hello/", GET]()
    .add_route["secret", "/secret", GET]()
    .add_route["banner", "/banner", GET]()
    .add_view[_erg_sync_read_view, route="sync_read"]()
    .add_view[_erg_sync_mut_view, route="sync_mut"]()
    .add_view[_erg_string_view, route="greet", renderer="string"]()
    .add_view[_erg_effect_view, route="effect_item"]()
    .add_view[_erg_hello_dir_view, route="hello_dir"]()
    .add_view[_erg_forbidden_trigger_view, route="secret"]()
    .add_view[
        RenderedSyncView[CoreEnv, String, _ErgBannerRenderer, _erg_banner_view],
        route="banner",
        renderer="erg_banner",
    ]()
    .add_notfound_view[_erg_notfound_view, append_slash=True]()
    .add_forbidden_view[_erg_forbidden_view]()
    .commit()
)

comptime _FULL_EXT_CFG = (
    Configurator()
    .include["tracing"](mer_tracing())
    .include["otel"](mer_otel())
    .include["sql"](mer_sql())
    .include["identity"](mer_identity())
    .include["web_security"](mer_web_security())
    .include["output_cache"](mer_output_cache())
    .add_route["home", "/", GET]()
    .add_route["ws_feed", "/ws", GET]()
    .add_websocket_view[_ErgWsMarker, route="ws_feed"]()
    .commit()
)


def _dispatch_erg_request(
    shared_svcs: CoreEnv.SharedServices,
    drv_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
    method: String,
    path: String,
    query_string: String = String(""),
) raises -> MerResponse:
    var req: Request = DummyRequest[CoreEnv](
        method,
        path,
        drv_mem,
        pay_alloc,
        query_string=query_string,
    ).build()
    req.max_render_bytes = 4096
    req.max_problem_bytes = 4096
    var cancel = RunCancellation.prepare(drv_mem)
    var env = CoreEnv(shared_svcs.try_clone(), cancel^, None)
    var eff = dispatch_configured_pipeline[
        type_of(_ERG_APP_CFG), NoneType, CoreEnv
    ](req)
    var exit = run_test_effect_exit(eff^, env^)
    _ = req^
    return expect_exit_ok(exit^)


def _run_erg_pipeline_checks(
    segs: MerSegments[MER_EXT_NONE],
    plan: MerResolvedPlan,
) raises:
    var drv_mem = segs.asgi_driver_mem.try_clone()
    var cln_mem = segs.asgi_cleanup_mem.try_clone()
    var ctrl_mem = segs.control_mem.try_clone()
    var rust_alloc = RegionAllocator(segs.asgi_rust_mem)
    var pay_alloc = RegionAllocator(segs.asgi_payload_mem)

    var asgi_rt = AsgiTokioRuntime.prepare(
        rust_alloc, drv_mem, plan.asgi_rust_budget, plan.tokio_config
    )
    var clk = TokioSleepingClock(asgi_rt.try_clone())
    var svcs = MerServices[MER_EXT_NONE].core(
        drv_mem.try_clone(),
        cln_mem.try_clone(),
        ctrl_mem.try_clone(),
        rust_alloc.try_clone(),
        pay_alloc.try_clone(),
        asgi_rt.try_clone(),
        clk^,
        max_render_bytes=plan.max_render_bytes,
        max_problem_bytes=plan.max_problem_bytes,
    )
    var shared_svcs = CoreEnv.share_services(svcs^, ctrl_mem)

    # 1. Pure sync view `def(Request) -> Response` + bound auto-tween header.
    var r_sync = _dispatch_erg_request(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/sync-read")
    )
    assert_equal(r_sync.status_code, UInt16(200))
    assert_equal(r_sync.body_kind, MER_BODY_BYTES)
    assert_equal(_response_body_str(r_sync), "sync-read-ok")
    assert_true(_header_eq(r_sync, "x-auto-tween", String("ok")))
    _ = r_sync^

    # 2. Mut sync view `def(mut Request) -> Response` staging `req.response`.
    var r_mut = _dispatch_erg_request(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/sync-mut")
    )
    assert_equal(r_mut.status_code, UInt16(200))
    assert_equal(_response_body_str(r_mut), "sync-mut:/sync-mut")
    assert_true(_header_eq(r_mut, "x-mut-draft", String("staged")))
    assert_true(_header_eq(r_mut, "x-auto-tween", String("ok")))
    _ = r_mut^

    # 3. Rendered string view `def(Request) -> String` (`renderer="string"`) + matchdict_or.
    var r_str = _dispatch_erg_request(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/greet/Alice")
    )
    assert_equal(r_str.status_code, UInt16(200))
    assert_equal(r_str.body_kind, MER_BODY_BYTES)
    assert_equal(_response_body_str(r_str), "Hello, Alice!")
    assert_true(_header_eq(r_str, "x-auto-tween", String("ok")))
    _ = r_str^

    # 4. Effectful view `def(mut Request) -> Effect[Response, MerError[NoneType], CoreEnv]`.
    var r_eff = _dispatch_erg_request(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/items/42")
    )
    assert_equal(r_eff.status_code, UInt16(200))
    assert_equal(_response_body_str(r_eff), "effect-ok:42")
    assert_true(_header_eq(r_eff, "x-auto-tween", String("ok")))
    _ = r_eff^

    # 5. Bound `EVENT_BEFORE_RENDER` subscriber injecting globals into rendered response.
    var r_banner = _dispatch_erg_request(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/banner")
    )
    assert_equal(r_banner.status_code, UInt16(200))
    assert_equal(
        _response_body_str(r_banner), "[BEFORE-RENDER]:rendered:/banner"
    )
    assert_true(_header_eq(r_banner, "x-auto-tween", String("ok")))
    _ = r_banner^

    var subs = build_configured_subscribers[type_of(_ERG_APP_CFG), CoreEnv]()
    var ev = BeforeRenderEvent(renderer_name=String("string"))
    subs.notify_before_render(ev)
    assert_equal(
        ev.get(String("banner_prefix")).or_else(String("")),
        "[BEFORE-RENDER]",
    )

    # 6. Bound `notfound_view` with `append_slash=True` -> 301 redirect on `/hello` -> `/hello/`.
    var r_slash = _dispatch_erg_request(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/hello")
    )
    assert_equal(r_slash.status_code, UInt16(301))
    assert_equal(r_slash.location, "/hello/")
    assert_true(_header_eq(r_slash, "location", String("/hello/")))
    assert_true(_header_eq(r_slash, "x-auto-tween", String("ok")))
    _ = r_slash^

    var r_slash_q = _dispatch_erg_request(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("GET"),
        String("/hello"),
        query_string=String("tab=1"),
    )
    assert_equal(r_slash_q.status_code, UInt16(301))
    assert_equal(r_slash_q.location, "/hello/?tab=1")
    assert_true(_header_eq(r_slash_q, "location", String("/hello/?tab=1")))
    assert_true(_header_eq(r_slash_q, "x-auto-tween", String("ok")))
    _ = r_slash_q^

    var r_hello_dir = _dispatch_erg_request(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/hello/")
    )
    assert_equal(r_hello_dir.status_code, UInt16(200))
    assert_equal(_response_body_str(r_hello_dir), "hello-dir-ok")
    assert_true(_header_eq(r_hello_dir, "x-auto-tween", String("ok")))
    _ = r_hello_dir^

    # 7. Bound `notfound_view` custom 404 body on unknown path.
    var r_404 = _dispatch_erg_request(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/unknown-path")
    )
    assert_equal(r_404.status_code, UInt16(404))
    assert_equal(_response_body_str(r_404), "custom-404:/unknown-path")
    assert_true(_header_eq(r_404, "x-auto-tween", String("ok")))
    _ = r_404^

    # 8. Bound `forbidden_view` recovering `MerError.forbidden(...)` into custom 403 body.
    var r_403 = _dispatch_erg_request(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/secret")
    )
    assert_equal(r_403.status_code, UInt16(403))
    assert_equal(_response_body_str(r_403), "custom-403:/secret")
    assert_true(_header_eq(r_403, "x-auto-tween", String("ok")))
    _ = r_403^

    # Deterministic reverse-order release before caller runs `check_mer_zero_leaks`.
    _ = shared_svcs^
    _ = asgi_rt^
    _ = pay_alloc^
    _ = rust_alloc^
    _ = ctrl_mem^
    _ = cln_mem^
    _ = drv_mem^


def _prepare_and_teardown_asgi_runtime(
    segs: MerSegments[MER_EXT_NONE],
    plan: MerResolvedPlan,
) raises:
    var drv_mem = segs.asgi_driver_mem.try_clone()
    var rust_alloc = RegionAllocator(segs.asgi_rust_mem)
    var asgi_rt = AsgiTokioRuntime.prepare(
        rust_alloc,
        drv_mem,
        plan.asgi_rust_budget,
        plan.tokio_config,
    )
    _ = asgi_rt^
    _ = rust_alloc^
    _ = drv_mem^


# ---------------------------------------------------------------------------
# 1. Dual HTTP Verbs (`GET`..`ANY` and `Method.GET`..`Method.ANY`)
# ---------------------------------------------------------------------------


def test_dual_http_verbs() raises:
    comptime assert GET == Method.GET
    comptime assert POST == Method.POST
    comptime assert PUT == Method.PUT
    comptime assert PATCH == Method.PATCH
    comptime assert DELETE == Method.DELETE
    comptime assert HEAD == Method.HEAD
    comptime assert OPTIONS == Method.OPTIONS
    comptime assert TRACE == Method.TRACE
    comptime assert CONNECT == Method.CONNECT
    comptime assert ANY == Method.ANY
    comptime assert (GET | HEAD) == (Method.GET | Method.HEAD)

    assert_equal(GET, Method.GET)
    assert_equal(POST, Method.POST)
    assert_equal(PUT, Method.PUT)
    assert_equal(PATCH, Method.PATCH)
    assert_equal(DELETE, Method.DELETE)
    assert_equal(HEAD, Method.HEAD)
    assert_equal(OPTIONS, Method.OPTIONS)
    assert_equal(TRACE, Method.TRACE)
    assert_equal(CONNECT, Method.CONNECT)
    assert_equal(ANY, Method.ANY)
    assert_equal(GET | HEAD, Method.GET | Method.HEAD)
    assert_equal(GET | POST | PUT, Method.GET | Method.POST | Method.PUT)
    assert_true((ANY & GET) == GET)
    assert_true((ANY & CONNECT) == CONNECT)
    assert_true(GET != POST)


# ---------------------------------------------------------------------------
# 2. Pyramid `Response` / `Request` Ergonomics
# ---------------------------------------------------------------------------


def test_response_and_request_ergonomics() raises:
    # Zero-copy `.rodata` literal constructor `Response("Hello World!")`.
    var static_resp = Response("Hello World!")
    assert_equal(static_resp.status_code, UInt16(200))
    assert_equal(static_resp.body_kind, MER_BODY_BYTES)
    assert_equal(static_resp.content_type, String(MER_CT_TEXT_PLAIN))
    assert_equal(_response_body_str(static_resp), "Hello World!")
    _ = static_resp^

    # Owned runtime String constructor `Response(String("Dynamic"))`.
    var dyn_resp = Response(String("Dynamic"))
    assert_equal(dyn_resp.status_code, UInt16(200))
    assert_equal(dyn_resp.body_kind, MER_BODY_TEXT)
    assert_equal(dyn_resp.content_type, String(MER_CT_TEXT_PLAIN))
    assert_equal(dyn_resp.body_text, "Dynamic")
    _ = dyn_resp^

    # Bare `Request` equals `MerRequest[CoreEnv]`.
    comptime assert Request == MerRequest[CoreEnv]

    # `req.matchdict_or("name", String("world"))` absent, empty, and present + 0 leaks.
    var mem = MerDummyMemory(
        control_slots=16,
        control_slot_bytes=4096,
        payload_slots=16,
        payload_slot_bytes=4096,
    )
    var req: Request = DummyRequest[CoreEnv](
        String("GET"),
        String("/greet"),
        mem.control_memory(),
        mem.payload_allocator(),
    ).build()
    assert_equal(_accepts_core_mer_request(req), "/greet")
    assert_equal(req.matchdict_or("name", String("world")), "world")
    req.set_matchdict_entry(String("name"), String(""))
    assert_equal(req.matchdict_or("name", String("world")), "world")
    req.set_matchdict_entry(String("name"), String("Alice"))
    assert_equal(req.matchdict_or("name", String("world")), "Alice")
    _ = req^
    assert_equal(mem.assert_zero_leaks(), 0)


# ---------------------------------------------------------------------------
# 3. Real `comptime` Callable Binding & Auto-Dispatch Pipeline (0 Leaks)
# ---------------------------------------------------------------------------


def test_configurator_callable_binding_and_auto_dispatch() raises:
    var limits = _ERG_APP_CFG.limits[
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=4,
        max_response_headers=16,
        drain_timeout_ms=1000,
    )
    var plan = limits.resolve_plan()
    var segs, sealed = carve_mer_segments[MER_EXT_NONE](plan.segment_plan)
    _run_erg_pipeline_checks(segs, plan)
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 4. `ProbedRustFloors`, Unified `ServerLimits`, 6-Bridge Demand & `make_server`
# ---------------------------------------------------------------------------


def test_probed_rust_floors_invariants() raises:
    comptime assert _NativeFloors.HAS_PROBED_FLOORS == True
    assert_true(_NativeFloors.HAS_PROBED_FLOORS)

    assert_true(_NativeFloors.MIN_SERVER_BASE_BYTES > 0)
    assert_true(_NativeFloors.MIN_SERVER_WS_DELTA_BYTES > 0)
    assert_true(_NativeFloors.MIN_TRACING_BASE_BYTES > 0)
    assert_true(_NativeFloors.MIN_OTEL_BASE_BYTES > 0)
    assert_true(_NativeFloors.MIN_SQL_BASE_BYTES > 0)
    assert_true(_NativeFloors.MIN_IDENTITY_BASE_BYTES > 0)
    assert_true(_NativeFloors.MIN_WEB_BASE_BYTES > 0)

    assert_true(_is_pow2_positive(_NativeFloors.REQUIRED_SERVER_ALIGN))
    assert_true(_is_pow2_positive(_NativeFloors.REQUIRED_TRACING_ALIGN))
    assert_true(_is_pow2_positive(_NativeFloors.REQUIRED_OTEL_ALIGN))
    assert_true(_is_pow2_positive(_NativeFloors.REQUIRED_SQL_ALIGN))
    assert_true(_is_pow2_positive(_NativeFloors.REQUIRED_IDENTITY_ALIGN))
    assert_true(_is_pow2_positive(_NativeFloors.REQUIRED_WEB_ALIGN))


def test_server_limits_coarse_app_pct_and_zero_leak_runtime() raises:
    var limits = ServerLimits[
        type_of(_MINIMAL_CFG),
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    var plan = limits.resolve_plan()

    assert_equal(plan.tokio_config.diag_entries, UInt32(0))
    assert_equal(plan.tokio_config.diag_messages, UInt32(0))
    assert_equal(plan.tokio_config.diag_bytes_per_message, UInt32(0))
    assert_equal(plan.tokio_config.diag_snapshots, UInt32(0))
    assert_equal(plan.host_capacities.native_byte_buffers, UInt32(0))
    assert_equal(plan.host_capacities.native_bytes_per_buffer, UInt32(0))
    assert_false(plan.host_capacities.enable_websockets)
    assert_equal(plan.host_capacities.max_ws_connections, UInt32(0))

    var min_root = required_root_bytes[MER_EXT_NONE](plan.segment_plan)
    assert_true(min_root <= 104 * MB)
    assert_equal(plan.total_root_bytes, 104 * MB)

    var segs, sealed = carve_mer_segments[MER_EXT_NONE](plan.segment_plan)
    _prepare_and_teardown_asgi_runtime(segs, plan)
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


def test_server_limits_fine_grained_split_and_runtime_memory() raises:
    # Fine-grained Mojo split mode via `server_limits[_MINIMAL_CFG, ...]`.
    var fine_limits = server_limits[
        _MINIMAL_CFG,
        memory=104 * MB,
        server_pct=80,
        driver_pct=4,
        payload_pct=10,
        cleanup_pct=3,
        control_pct=3,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    var fine_plan = fine_limits.resolve_plan()
    assert_true(
        required_root_bytes[MER_EXT_NONE](fine_plan.segment_plan) <= 104 * MB
    )
    assert_true(fine_plan.segment_plan.slots.driver_slots > 0)
    assert_true(fine_plan.segment_plan.slots.payload_slots > 0)
    assert_true(fine_plan.segment_plan.slots.cleanup_slots > 0)
    assert_true(fine_plan.segment_plan.slots.control_slots > 0)

    # Runtime `memory_bytes=` mode (`memory=0`, passing `memory_bytes=104 * MB`).
    var rt_limits = _MINIMAL_CFG.limits[
        memory=0,
        server_pct=80,
        app_pct=20,
    ](
        memory_bytes=104 * MB,
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    var rt_plan = rt_limits.resolve_plan()
    assert_equal(rt_plan.total_root_bytes, 104 * MB)
    assert_true(
        required_root_bytes[MER_EXT_NONE](rt_plan.segment_plan) <= 104 * MB
    )


def test_server_limits_strict_under_demand_refusal() raises:
    # Query exact Rust demand at `max_concurrency=16`, then size a runtime budget where
    # `server_pct=1` yields `0.90 * min_total_bytes` (strictly under demand) while `app_pct=99`
    # satisfies Mojo core layouts, proving strict `MerBudgetError.SegmentUnderDemand` refusal.
    var baseline_limits = _MINIMAL_CFG.limits[
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )
    var baseline_plan = baseline_limits.resolve_plan()
    var exact_demand = query_rust_demand(
        baseline_plan.tokio_config, baseline_plan.host_capacities
    )
    var under_root_bytes = exact_demand.min_total_bytes * 90

    var under_limits = _MINIMAL_CFG.limits[
        memory=0,
        server_pct=1,
        app_pct=99,
    ](
        memory_bytes=under_root_bytes,
        max_concurrency=16,
        max_response_headers=16,
        drain_timeout_ms=3000,
    )

    var saw_under_demand = False
    try:
        var bad_plan = under_limits.resolve_plan()
        _ = bad_plan^
    except err:
        assert_equal(err.kind, MerBudgetError.SegmentUnderDemand)
        assert_equal(String(err.segment_name), "MerAsgiRustSeg")
        assert_true(err.configured_bytes < err.required_bytes)
        assert_equal(err.required_bytes, exact_demand.min_total_bytes)
        saw_under_demand = True
    assert_true(saw_under_demand)


def test_server_limits_full_multi_extension_11_segments() raises:
    assert_equal(ext_active_segment_count(_FULL_EXT_CFG.ExtensionsMask), 11)
    assert_equal(_FULL_EXT_CFG.introspector().active_segment_count(), 11)

    var full_limits = ServerLimits[
        type_of(_FULL_EXT_CFG),
        memory=512 * MB,
        server_pct=24,
        app_pct=12,
        tracing_pct=6,
        otel_pct=12,
        sql_pct=16,
        identity_pct=16,
        web_pct=8,
        cache_pct=6,
    ](
        max_concurrency=4,
        max_response_headers=32,
        drain_timeout_ms=3000,
        ws=WsLimits(max_connections=2, max_message_bytes=4 * KB),
        tracing=TracingLimits(
            max_spans=16,
            max_name_bytes=64,
            max_annotations=4,
            max_annotation_bytes=64,
            span_level=TRACING_SPAN_LEVEL_INFO,
        ),
        otel=OtelLimits(
            service_name=String("mer-erg-test"),
            scope_name=String("mer.erg.test"),
            console=False,
            max_spans=8,
            max_metrics=4,
            export_batches=2,
            export_bytes_per_batch=1024,
        ),
        sql=SqlLimits(
            db_path=String(":memory:"),
            max_connections=2,
            max_sessions=2,
            max_rows_per_query=16,
            max_row_bytes=256,
            max_prepared_statements=4,
        ),
        identity=IdentityLimits(
            max_in_flight=2,
            password_workers=1,
            max_record_bytes=256,
        ),
        web=WebSecurityLimits(max_csp_header_bytes=512),
        cache=CacheLimits(max_entries=16, max_entry_bytes=4 * KB),
    )

    var full_plan = full_limits.resolve_plan()
    assert_true(Bool(full_plan.tracing_budget))
    assert_true(Bool(full_plan.otel_budget))
    assert_true(Bool(full_plan.sql_budget))
    assert_true(Bool(full_plan.identity_budget))
    assert_true(Bool(full_plan.web_budget))
    assert_true(Bool(full_plan.cache_limits))
    assert_true(full_plan.host_capacities.enable_websockets)
    assert_equal(full_plan.host_capacities.max_ws_connections, UInt32(2))
    assert_true(
        required_root_bytes[_FULL_EXT_CFG.ExtensionsMask](
            full_plan.segment_plan
        )
        <= 512 * MB
    )


def test_make_server_strict_validation() raises:
    # 1. Valid `make_server("127.0.0.1", 0, app^, limits^)` succeeds cleanly.
    var ok_app = _MINIMAL_CFG.make_asgi_app()
    var ok_limits = _MINIMAL_CFG.limits[
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=8,
        max_response_headers=16,
        drain_timeout_ms=1000,
    )
    var ok_srv = make_server("127.0.0.1", 0, ok_app^, ok_limits^)
    assert_equal(ok_srv.bind_address, "127.0.0.1:0")
    assert_equal(ok_srv.plan.max_response_headers, 16)
    _ = ok_srv^

    # 2. Empty host rejected strictly (zero silent clamps).
    var empty_host_rejected = False
    try:
        var app1 = _MINIMAL_CFG.make_asgi_app()
        var lim1 = _MINIMAL_CFG.limits[
            memory=104 * MB,
            server_pct=80,
            app_pct=20,
        ](
            max_concurrency=8,
            max_response_headers=16,
            drain_timeout_ms=1000,
        )
        var bad_srv = make_server("", 0, app1^, lim1^)
        _ = bad_srv^
    except err:
        assert_true(err.is_config())
        _ = err^
        empty_host_rejected = True
    assert_true(empty_host_rejected)

    # 3. Port 70000 (out of RFC 9293 0..=65535 range) rejected strictly.
    var bad_port_rejected = False
    try:
        var app2 = _MINIMAL_CFG.make_asgi_app()
        var lim2 = _MINIMAL_CFG.limits[
            memory=104 * MB,
            server_pct=80,
            app_pct=20,
        ](
            max_concurrency=8,
            max_response_headers=16,
            drain_timeout_ms=1000,
        )
        var bad_srv = make_server("127.0.0.1", 70000, app2^, lim2^)
        _ = bad_srv^
    except err:
        assert_true(err.is_config())
        _ = err^
        bad_port_rejected = True
    assert_true(bad_port_rejected)

    # 4. `max_response_headers > MaxHeaders` rejected strictly (zero silent clamps).
    var bad_headers_rejected = False
    try:
        var app3 = _MINIMAL_CFG.make_asgi_app()
        var lim3 = _MINIMAL_CFG.limits[
            memory=104 * MB,
            server_pct=80,
            app_pct=20,
        ](
            max_concurrency=8,
            max_response_headers=16,
            drain_timeout_ms=1000,
        )
        var bad_srv = make_server[MaxHeaders=8]("127.0.0.1", 0, app3^, lim3^)
        _ = bad_srv^
    except err:
        assert_true(err.is_config())
        _ = err^
        bad_headers_rejected = True
    assert_true(bad_headers_rejected)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
