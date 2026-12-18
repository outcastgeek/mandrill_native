"""Phase E5 + Addendum 5 positive unit & runtime tests for `@mpkgs/mer` ergonomics,
`comptime` callable binding, auto-dispatch pipeline, live `comptime_query_*_demand` /
`comptime_assert_exact_asgi_demand`, unified feature-gated `ServerLimits`, 6-bridge
demand-to-budget resolution, Pyramid permissions / explicit tweens / `mer_retry` + `mer_tm`,
Turso MVCC `SqlLimits`, Pyramid/Alembic `parse_mer_cli_args`, and `make_server` validation.

Links against the deduplicated 6-crate Rust staticlib bundle and live `--interpreter-libs`
`comptime` demand queries, verifying zero silent clamps and 0 leaked bytes.
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_size_t
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from effect import (
    Effect,
    EffectConstruction,
    MemoryLayout,
    Outcome,
    PreparedMemory,
    RegionAllocator,
    RunCancellation,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.schema.issue import SchemaIssue
from effect.schema.owned_writer import JsonWriter
from asgi import (
    ASGI_PENDING,
    ASGI_PROTOCOL_HTTP1,
    ASGI_TOKIO_MIN_WORKER_THREADS,
    AsgiHostCapacities,
    AsgiScope,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    CAsgiQuickReply,
    TokioSleepingClock,
    comptime_query_asgi_demand,
    query_rust_demand,
)
from effect_html import HtmlNode, HtmlSink, cls, inert_html
from effect_otel import (
    OTEL_MIN_CONTROL_FRAMES,
    OtelCapacity,
    comptime_query_otel_demand,
)
from effect_server_identity import (
    IDENTITY_SCOPE_HEADER_BYTES,
    IdentityCapacity,
    comptime_query_identity_demand,
)
from effect_server_web import WebCapacities, comptime_query_web_demand
from effect_sql import (
    RecoveryDecision,
    SqlCapacities,
    SqlTransactionMode,
    comptime_query_sql_demand,
)
from effect_tracing import (
    TRACING_MIN_CONTROL_FRAMES,
    TRACING_SPAN_LEVEL_INFO,
    TracingCapacity,
    comptime_query_tracing_demand,
)
from mer import (
    ACLHelper,
    ANY,
    AclProvider,
    AllowAllSecurityPolicy,
    BeforeRenderEvent,
    CONNECT,
    CacheLimits,
    Configurator,
    CoreEnv,
    DELETE,
    EVENT_BEFORE_RENDER,
    Everyone,
    GET,
    HEAD,
    HTTP1_MIN_READ_BUFFER_BYTES,
    IdentityLimits,
    KB,
    Locatable,
    MB,
    MER_BODY_BYTES,
    MER_BODY_TEXT,
    MER_EXT_NONE,
    MER_EXT_SQL,
    MER_RETRY_TWEEN_NAME,
    MER_TM_TWEEN_NAME,
    MerAclAce,
    MerAppInitContext,
    MerAuthHeaders,
    MerBudgetError,
    MerCliCommand,
    MerEffectCallableRootFactory,
    MerEnv,
    MerEnvHandler,
    MerError,
    MerFormParams,
    MerIdentity,
    MerJsonWritable,
    MerPermissionResult,
    MerRenderGlobals,
    MerRenderer,
    MerRequest,
    MerResolvedPlan,
    MerResponse,
    MerRetryPolicy,
    MerSecurityPolicy,
    MerSegments,
    MerServices,
    MerSyncCallableRootFactory,
    MerTeardownReport,
    MerTmPolicy,
    Method,
    NO_PERMISSION_REQUIRED,
    OPTIONS,
    OtelLimits,
    PATCH,
    POST,
    PUT,
    RFC9113_HTTP2_HEADER_TABLE_BYTES,
    RenderedSyncView,
    Request,
    Response,
    ServerLimits,
    SqlLimits,
    SyncTraversable,
    TRACE,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TracingLimits,
    WebSecurityLimits,
    WsLimits,
    apply_traversal_to_request,
    build_configured_subscribers,
    carve_mer_segments,
    check_mer_zero_leaks,
    comptime_assert_exact_asgi_demand,
    comptime_assert_exact_identity_demand,
    comptime_assert_exact_sql_demand,
    dispatch_configured_pipeline,
    env_effect_construction,
    env_fail,
    env_succeed,
    has_configured_subscribers,
    make_server,
    mer_identity,
    mer_on_memory_error,
    mer_otel,
    mer_output_cache,
    mer_retry,
    mer_sql,
    mer_tm,
    mer_tracing,
    mer_web_security,
    parse_mer_cli_args,
    required_root_bytes,
    server_limits,
    traverse_sync,
    wrap_request_lifecycle_ensuring,
)
from mer.config import ext_active_segment_count
from mer.http import (
    MER_CT_APPLICATION_JSON,
    MER_CT_TEXT_HTML,
    MER_CT_TEXT_PLAIN,
)
from mer.renderers import render_string_response
from mer.traversal import extract_hybrid_traverse_path_from_request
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


def _accepts_core_mer_request(req: MerRequest) -> String:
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
    return req.succeed[Response, NoneType, CoreEnv](resp^)


def _erg_hello_dir_view(req: Request) -> Response:
    _ = req
    return Response("hello-dir-ok")


def _erg_forbidden_trigger_view(
    mut req: Request,
) -> Effect[Response, MerError[NoneType], CoreEnv]:
    return req.fail[Response, NoneType, CoreEnv](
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
    mut env: CoreEnv,
    next: MerEnvHandler[NoneType, CoreEnv],
) -> Effect[Response, MerError[NoneType], CoreEnv]:
    var eff = next(env)
    try:
        var c = env_effect_construction[NoneType, CoreEnv](env)
        return eff^.map_with_storage[
            NoneType, MerResponse, _erg_stamp_auto_tween
        ](c, NoneType())
    except mem_err:
        _ = eff^
        return env_fail[MerResponse, NoneType, CoreEnv](
            env, MerError[NoneType].from_memory(mem_err)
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
        RenderedSyncView[String, _ErgBannerRenderer, _erg_banner_view],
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
    var req: Request = DummyRequest(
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
    var prev = env.attach_request(req^)
    _ = prev^
    var eff = dispatch_configured_pipeline[
        type_of(_ERG_APP_CFG), NoneType, CoreEnv
    ](env)
    var c = env_effect_construction[NoneType, CoreEnv](env)
    var wrapped = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, CoreEnv
    ](c, eff^)
    var exit = run_test_effect_exit(wrapped^, env^)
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

    var subs = build_configured_subscribers[type_of(_ERG_APP_CFG)]()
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

    # Bare `Request` equals unparameterized `MerRequest`.
    comptime assert Request == MerRequest

    # `req.matchdict_or("name", String("world"))` absent, empty, and present + 0 leaks.
    var mem = MerDummyMemory(
        control_slots=16,
        control_slot_bytes=4096,
        payload_slots=16,
        payload_slot_bytes=4096,
    )
    var req: Request = DummyRequest(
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
# 4. Live `comptime_query_*_demand`, `comptime_assert_exact_asgi_demand`,
#    Unified `ServerLimits`, 6-Bridge Demand & `make_server`
# ---------------------------------------------------------------------------


def _test_comptime_base_tokio() -> AsgiTokioConfig:
    return AsgiTokioConfig(
        worker_threads=ASGI_TOKIO_MIN_WORKER_THREADS,
        max_blocking_threads=ASGI_TOKIO_MIN_WORKER_THREADS,
        task_admission_limit=UInt32(4),
        blocking_admission_limit=ASGI_TOKIO_MIN_WORKER_THREADS,
        prepared_timers=UInt32(0),
        install_os_signal_cancel=False,
        diag_entries=UInt32(0),
        diag_messages=UInt32(0),
        diag_bytes_per_message=UInt32(0),
        diag_snapshots=UInt32(0),
    )


def _test_comptime_base_host[has_ws: Bool]() -> AsgiHostCapacities:
    comptime ws_conns = UInt32(1) if has_ws else UInt32(0)
    comptime ws_bytes = UInt32(1024) if has_ws else UInt32(0)
    comptime ws_max_write = UInt32(2048) if has_ws else UInt32(0)
    return AsgiHostCapacities(
        max_connections=UInt32(1),
        max_concurrent_requests=UInt32(1),
        max_queued_requests=UInt32(0),
        queue_wait_ms=UInt32(0),
        body_frames_per_request=UInt32(1),
        max_body_chunk_bytes=UInt32(HTTP1_MIN_READ_BUFFER_BYTES),
        native_byte_buffers=UInt32(0),
        native_bytes_per_buffer=UInt32(0),
        max_response_header_fields=UInt32(1),
        max_response_header_bytes=UInt32(RFC9113_HTTP2_HEADER_TABLE_BYTES),
        max_ws_connections=ws_conns,
        ws_max_message_bytes=ws_bytes,
        ws_read_buffer_bytes=ws_bytes,
        ws_write_buffer_bytes=ws_bytes,
        ws_max_write_buffer_bytes=ws_max_write,
        ws_max_frame_bytes=ws_bytes,
        max_scope_extensions=UInt32(1),
        drain_timeout_ms=UInt32(1000),
        http1_header_timeout_ms=UInt32(0),
        idle_timeout_ms=UInt32(0),
        protocols=ASGI_PROTOCOL_HTTP1,
        enable_websockets=has_ws,
        enable_lifespan=True,
    )


def _test_comptime_base_tracing() -> TracingCapacity:
    return TracingCapacity(
        spans=1,
        name_bytes=1,
        annotations=0,
        annotation_bytes=0,
        controls_frames=TRACING_MIN_CONTROL_FRAMES,
        diagnostic_entries=1,
        diagnostic_message_bytes=1,
        diagnostic_snapshots=1,
        span_level=TRACING_SPAN_LEVEL_INFO,
    )


def _test_comptime_base_otel() -> OtelCapacity:
    return OtelCapacity(
        spans=1,
        name_bytes=1,
        annotations=0,
        annotation_bytes=0,
        signal_records=1,
        signal_record_bytes=1,
        event_name_bytes=1,
        signal_attributes=1,
        signal_links=0,
        metric_descriptors=1,
        metric_series_per_descriptor=1,
        metric_drafts=1,
        metric_labels_per_series=1,
        metric_label_bytes_per_series=1,
        propagation_carriers=1,
        propagation_fields=1,
        propagation_values=1,
        propagation_bytes=1,
        export_batches=1,
        export_bytes_per_batch=1,
        controls_frames=OTEL_MIN_CONTROL_FRAMES,
        diagnostic_entries=1,
        diagnostic_message_bytes=1,
        diagnostic_snapshots=1,
        lifecycle_additional_observers=0,
        shutdown_workers=1,
        shutdown_panic_bytes=1,
        shutdown_worker_stack_bytes=64 * 1024,
        parker_slots=1,
        run_frame_size=RFC9113_HTTP2_HEADER_TABLE_BYTES,
        blocking_queue_capacity=1,
        blocking_workers=1,
        context_slots=1,
    )


def _test_comptime_base_sql() -> SqlCapacities:
    return SqlCapacities(
        max_connections=UInt32(1),
        sessions=UInt32(1),
        frames_per_session=UInt32(1),
        row_lanes=UInt32(1),
        rows_per_lane=UInt32(1),
        max_columns_per_row=UInt32(1),
        bytes_per_row=UInt32(1),
        column_name_bytes=UInt32(1),
        column_type_bytes=UInt32(1),
        prepared_statements=UInt32(1),
        statement_sql_bytes=UInt32(1),
        statement_bindings=UInt32(1),
        statement_binding_bytes=UInt32(1),
        prepared_batches=UInt32(1),
        statements_per_batch=UInt32(1),
        result_outputs=UInt32(1),
        rows_per_output=UInt32(1),
        cleanup_buffers=UInt32(1),
        cleanup_retained_entries=UInt32(0),
        panic_slots=UInt32(0),
        panic_bytes_per_message=UInt32(0),
        recipe_frames=UInt32(2),
    )


def _test_comptime_base_identity() -> IdentityCapacity:
    return IdentityCapacity(
        workflow_admission=UInt32(1),
        password_workers=UInt32(1),
        password_managers=UInt32(1),
        max_blocking_threads=UInt32(1),
        invocations=UInt32(1),
        security_records_per_invocation=UInt32(1),
        security_record_bytes=UInt32(IDENTITY_SCOPE_HEADER_BYTES),
        record_operations=UInt32(1),
        record_bytes=UInt32(IDENTITY_SCOPE_HEADER_BYTES),
        challenge_capacity=UInt32(1),
        scope_payload_bytes=UInt32(IDENTITY_SCOPE_HEADER_BYTES),
        result_text_bytes=UInt32(IDENTITY_SCOPE_HEADER_BYTES),
        grants_per_admitted_lane=UInt32(1),
    )


def _test_comptime_base_web() -> WebCapacities:
    return WebCapacities(
        method_override_form_bytes=UInt32(0),
        method_override_form_fields=UInt32(0),
        prometheus_max_scrapes=UInt32(0),
        prometheus_output_bytes=UInt32(0),
        prometheus_collector_capacity=UInt32(0),
        prometheus_metric_name_bytes=UInt32(0),
        prometheus_body_frames=UInt32(0),
        prometheus_body_chunk_bytes=UInt32(0),
        prometheus_host_drain_timeout_ms=UInt32(0),
        prometheus_panic_message_bytes=UInt32(0),
        max_csp_header_bytes=UInt32(0),
        max_concurrent_requests=UInt32(1),
        diagnostics_concurrency=UInt32(0),
        sql_probe_concurrency=UInt32(0),
        prometheus_enabled=False,
        auth_max_in_flight=UInt32(0),
        auth_queue_limit=UInt32(0),
    )


def test_live_comptime_demand_queries_and_exact_asgi_assert() raises:
    comptime asgi_base = comptime_query_asgi_demand[
        _test_comptime_base_tokio(), _test_comptime_base_host[False]()
    ]()
    comptime asgi_ws = comptime_query_asgi_demand[
        _test_comptime_base_tokio(), _test_comptime_base_host[True]()
    ]()
    comptime tracing_base = comptime_query_tracing_demand[
        _test_comptime_base_tracing()
    ]()
    comptime otel_base = comptime_query_otel_demand[
        _test_comptime_base_otel()
    ]()
    comptime sql_base = comptime_query_sql_demand[_test_comptime_base_sql()]()
    comptime identity_base = comptime_query_identity_demand[
        _test_comptime_base_identity()
    ]()
    comptime web_base = comptime_query_web_demand[_test_comptime_base_web()]()

    # Exact comptime assertions over live `--interpreter-libs` Rust demand queries.
    comptime_assert_exact_asgi_demand[
        _test_comptime_base_tokio(),
        _test_comptime_base_host[False](),
        asgi_base.min_total_bytes,
    ]()
    comptime_assert_exact_asgi_demand[
        _test_comptime_base_tokio(),
        _test_comptime_base_host[True](),
        asgi_ws.min_total_bytes,
    ]()
    comptime_assert_exact_sql_demand[
        _test_comptime_base_sql(), sql_base.min_total_bytes
    ]()
    comptime_assert_exact_identity_demand[
        _test_comptime_base_identity(), identity_base.min_total_bytes
    ]()

    assert_true(asgi_base.min_total_bytes > 0)
    assert_true(asgi_ws.min_total_bytes > asgi_base.min_total_bytes)
    assert_true(tracing_base.min_total_bytes > 0)
    assert_true(otel_base.min_total_bytes > 0)
    assert_true(sql_base.min_total_bytes > 0)
    assert_true(identity_base.min_total_bytes > 0)
    assert_true(web_base.min_total_bytes > 0)

    assert_true(_is_pow2_positive(asgi_base.required_align))
    assert_true(_is_pow2_positive(tracing_base.required_alignment))
    assert_true(_is_pow2_positive(otel_base.required_alignment))
    assert_true(_is_pow2_positive(sql_base.required_align))
    assert_true(_is_pow2_positive(identity_base.required_align))
    assert_true(_is_pow2_positive(web_base.required_alignment))

    # Runtime `query_rust_demand` MUST match live `comptime_query_asgi_demand` identically.
    var rt_demand = query_rust_demand(
        _test_comptime_base_tokio(), _test_comptime_base_host[False]()
    )
    assert_equal(rt_demand.min_total_bytes, asgi_base.min_total_bytes)
    assert_equal(rt_demand.required_alignment, asgi_base.required_align)

    # Confirm 0 leaked bytes on carve + runtime prepare/teardown using minimal limits.
    var limits = _MINIMAL_CFG.limits[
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
    _prepare_and_teardown_asgi_runtime(segs, plan)
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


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
    var ok_srv = make_server("127.0.0.1", 0, ok_app^, ok_limits^).with_identity_auth_modes(
        cookie_auth=True, bearer_auth=False, edge_authz=True
    )
    assert_equal(ok_srv.bind_address, "127.0.0.1:0")
    assert_equal(ok_srv.plan.max_response_headers, 16)
    assert_true(ok_srv._identity_enable_cookie_auth)
    assert_false(ok_srv._identity_enable_bearer_auth)
    assert_true(ok_srv._identity_edge_authz)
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


# ---------------------------------------------------------------------------
# 5. Phase F0 Fixtures: Direct `HtmlNode` & `MerJsonWritable`, Auto Traversal
#    + ACL + CSRF, and `with_app_state[T]` + `make_server` Lifecycle Hooks
# ---------------------------------------------------------------------------


@fieldwise_init
struct _F0GreetingNode(HtmlNode, Movable):
    var heading: String
    var detail: String

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        var h = inert_html()
        var el = h.section(
            (cls(StringSpan("greeting")),),
            (
                h.h1((), (h.text(StringSpan(self.heading)),)),
                h.p((), (h.text(StringSpan(self.detail)),)),
            ),
        )
        el.emit_node(sink)


@fieldwise_init
struct _F0ItemJson(MerJsonWritable, Movable):
    var id: Int64
    var title: String
    var published: Bool

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("id"))
        w.i64(self.id)
        w.property(StringSpan("title"))
        w.string(StringSpan(self.title))
        w.property(StringSpan("published"))
        w.boolean(self.published)
        w.end_object()


def _f0_sync_read_html_view(req: Request) -> _F0GreetingNode:
    return _F0GreetingNode(
        String("Hello <")
        + req.matchdict_or("name", String("Ada"))
        + String(">"),
        String("sync-read-html"),
    )


def _f0_sync_mut_html_view(mut req: Request) -> _F0GreetingNode:
    req.response.set_header(String("X-Html-Mode"), String("mut"))
    return _F0GreetingNode(String("Mut View"), req.path())


def _f0_raising_html_view(
    mut req: Request,
) raises MerError[NoneType] -> _F0GreetingNode:
    if req.path() == "/html-raise-403":
        raise MerError[NoneType].forbidden(String("html-forbidden"))
    return _F0GreetingNode(String("Raised Ok"), req.path())


def _f0_effect_html_view(
    mut req: Request,
) -> Effect[_F0GreetingNode, MerError[NoneType], CoreEnv]:
    req.response.set_header(String("X-Html-Mode"), String("effect"))
    return req.succeed[_F0GreetingNode, NoneType, CoreEnv](
        _F0GreetingNode(
            String("Async & Safe"),
            req.matchdict_or("slug", String("home")),
        )
    )


def _f0_sync_read_json_view(req: Request) -> _F0ItemJson:
    _ = req
    return _F0ItemJson(Int64(7), String('Hello "Mer"'), True)


def _f0_sync_mut_json_view(mut req: Request) -> _F0ItemJson:
    req.response.set_header(String("X-Json-Mode"), String("mut"))
    return _F0ItemJson(Int64(11), req.path(), False)


def _f0_raising_json_view(
    mut req: Request,
) raises MerError[NoneType] -> _F0ItemJson:
    return _F0ItemJson(Int64(13), req.path(), True)


def _f0_effect_json_view(
    mut req: Request,
) -> Effect[_F0ItemJson, MerError[NoneType], CoreEnv]:
    req.response.set_header(String("X-Json-Mode"), String("effect"))
    return req.succeed[_F0ItemJson, NoneType, CoreEnv](
        _F0ItemJson(Int64(42), req.matchdict_or("slug", String("item")), True)
    )


def _f0_html_notfound_view(req: Request) -> _F0GreetingNode:
    return _F0GreetingNode(String("Missing"), req.path())


def _f0_json_forbidden_view(req: Request) -> _F0ItemJson:
    return _F0ItemJson(Int64(403), req.path(), False)


comptime _F0_DIRECT_VIEW_CFG = (
    Configurator()
    .add_subscriber[EVENT_BEFORE_RENDER, _erg_before_render]()
    .add_route["html_read", "/html-read/{name}", GET]()
    .add_route["html_mut", "/html-mut", GET]()
    .add_route["html_raise_ok", "/html-raise-ok", GET]()
    .add_route["html_raise_403", "/html-raise-403", GET]()
    .add_route["html_eff", "/html-eff/{slug}", GET]()
    .add_route["json_read", "/json-read", GET]()
    .add_route["json_mut", "/json-mut", GET]()
    .add_route["json_raise", "/json-raise", GET]()
    .add_route["json_eff", "/json-eff/{slug}", GET]()
    .add_view[_f0_sync_read_html_view, route="html_read"]()
    .add_view[_f0_sync_mut_html_view, route="html_mut"]()
    .add_view[_f0_raising_html_view, route="html_raise_ok"]()
    .add_view[_f0_raising_html_view, route="html_raise_403"]()
    .add_view[_f0_effect_html_view, route="html_eff"]()
    .add_view[_f0_sync_read_json_view, route="json_read"]()
    .add_view[_f0_sync_mut_json_view, route="json_mut"]()
    .add_view[_f0_raising_json_view, route="json_raise"]()
    .add_view[_f0_effect_json_view, route="json_eff"]()
    .add_notfound_view[_f0_html_notfound_view]()
    .add_forbidden_view[_f0_json_forbidden_view]()
    .commit()
)


def _dispatch_f0_direct(
    shared_svcs: CoreEnv.SharedServices,
    drv_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
    path: String,
) raises -> MerResponse:
    var req: Request = DummyRequest(
        String("GET"),
        path,
        drv_mem,
        pay_alloc,
    ).build()
    req.max_render_bytes = 4096
    req.max_problem_bytes = 4096
    var cancel = RunCancellation.prepare(drv_mem)
    var env = CoreEnv(shared_svcs.try_clone(), cancel^, None)
    var prev = env.attach_request(req^)
    _ = prev^
    var eff = dispatch_configured_pipeline[
        type_of(_F0_DIRECT_VIEW_CFG), NoneType, CoreEnv
    ](env)
    var c = env_effect_construction[NoneType, CoreEnv](env)
    var wrapped = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, CoreEnv
    ](c, eff^)
    var exit = run_test_effect_exit(wrapped^, env^)
    return expect_exit_ok(exit^)


def _run_f0_direct_view_checks(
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

    # 1. Sync read-only `HtmlNode` view (escaped HTML5 + Content-Type).
    var r_html_read = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/html-read/Ada")
    )
    assert_equal(r_html_read.status_code, UInt16(200))
    assert_equal(r_html_read.content_type, String(MER_CT_TEXT_HTML))
    assert_equal(
        _response_body_str(r_html_read),
        (
            '<section class="greeting"><h1>Hello'
            " &lt;Ada&gt;</h1><p>sync-read-html</p></section>"
        ),
    )
    _ = r_html_read^

    # 2. Sync mutable `HtmlNode` view staging `req.response` header.
    var r_html_mut = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/html-mut")
    )
    assert_equal(r_html_mut.status_code, UInt16(200))
    assert_equal(r_html_mut.content_type, String(MER_CT_TEXT_HTML))
    assert_equal(
        _response_body_str(r_html_mut),
        '<section class="greeting"><h1>Mut View</h1><p>/html-mut</p></section>',
    )
    assert_true(_header_eq(r_html_mut, "x-html-mode", String("mut")))
    _ = r_html_mut^

    # 3. Raising `HtmlNode` view (success + 403 routed through JSON forbidden view).
    var r_html_ok = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/html-raise-ok")
    )
    assert_equal(r_html_ok.status_code, UInt16(200))
    assert_equal(
        _response_body_str(r_html_ok),
        (
            '<section class="greeting"><h1>Raised'
            " Ok</h1><p>/html-raise-ok</p></section>"
        ),
    )
    _ = r_html_ok^

    var r_html_403 = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/html-raise-403")
    )
    assert_equal(r_html_403.status_code, UInt16(403))
    assert_equal(r_html_403.content_type, String(MER_CT_APPLICATION_JSON))
    assert_equal(
        _response_body_str(r_html_403),
        '{"id":403,"title":"/html-raise-403","published":false}',
    )
    _ = r_html_403^

    # 4. Effectful `HtmlNode` view + staged header merge.
    var r_html_eff = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/html-eff/intro")
    )
    assert_equal(r_html_eff.status_code, UInt16(200))
    assert_equal(r_html_eff.content_type, String(MER_CT_TEXT_HTML))
    assert_equal(
        _response_body_str(r_html_eff),
        (
            '<section class="greeting"><h1>Async &amp;'
            " Safe</h1><p>intro</p></section>"
        ),
    )
    assert_true(_header_eq(r_html_eff, "x-html-mode", String("effect")))
    _ = r_html_eff^

    # 5. Sync read-only, mutable, raising, and effectful `MerJsonWritable` views.
    var r_json_read = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/json-read")
    )
    assert_equal(r_json_read.status_code, UInt16(200))
    assert_equal(r_json_read.content_type, String(MER_CT_APPLICATION_JSON))
    assert_equal(
        _response_body_str(r_json_read),
        '{"id":7,"title":"Hello \\"Mer\\"","published":true}',
    )
    _ = r_json_read^

    var r_json_mut = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/json-mut")
    )
    assert_equal(r_json_mut.status_code, UInt16(200))
    assert_equal(r_json_mut.content_type, String(MER_CT_APPLICATION_JSON))
    assert_equal(
        _response_body_str(r_json_mut),
        '{"id":11,"title":"/json-mut","published":false}',
    )
    assert_true(_header_eq(r_json_mut, "x-json-mode", String("mut")))
    _ = r_json_mut^

    var r_json_raise = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/json-raise")
    )
    assert_equal(r_json_raise.status_code, UInt16(200))
    assert_equal(
        _response_body_str(r_json_raise),
        '{"id":13,"title":"/json-raise","published":true}',
    )
    _ = r_json_raise^

    var r_json_eff = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/json-eff/widget")
    )
    assert_equal(r_json_eff.status_code, UInt16(200))
    assert_equal(r_json_eff.content_type, String(MER_CT_APPLICATION_JSON))
    assert_equal(
        _response_body_str(r_json_eff),
        '{"id":42,"title":"widget","published":true}',
    )
    assert_true(_header_eq(r_json_eff, "x-json-mode", String("effect")))
    _ = r_json_eff^

    # 6. Bound `HtmlNode` `notfound_view` preserves 404 status and HTML5 Content-Type.
    var r_404 = _dispatch_f0_direct(
        shared_svcs, drv_mem, pay_alloc, String("/does-not-exist")
    )
    assert_equal(r_404.status_code, UInt16(404))
    assert_equal(r_404.content_type, String(MER_CT_TEXT_HTML))
    assert_equal(
        _response_body_str(r_404),
        (
            "<section"
            ' class="greeting"><h1>Missing</h1><p>/does-not-exist</p></section>'
        ),
    )
    _ = r_404^

    # 7. Verify `EVENT_BEFORE_RENDER` subscriber configured and fires cleanly.
    assert_true(
        has_configured_subscribers[
            type_of(_F0_DIRECT_VIEW_CFG), EVENT_BEFORE_RENDER
        ]()
    )
    var subs = build_configured_subscribers[type_of(_F0_DIRECT_VIEW_CFG)]()
    var ev_html = BeforeRenderEvent(renderer_name=String("html"))
    subs.notify_before_render(ev_html)
    assert_equal(
        ev_html.get(String("banner_prefix")).or_else(String("")),
        "[BEFORE-RENDER]",
    )
    var ev_json = BeforeRenderEvent(renderer_name=String("json"))
    subs.notify_before_render(ev_json)
    assert_equal(
        ev_json.get(String("banner_prefix")).or_else(String("")),
        "[BEFORE-RENDER]",
    )

    # 8. `req.html(...)`, `req.json(...)`, `req.redirect(...)`, `req.see_other(...)`,
    #    and `MerFormParams.{get_string, require_string, extract_secret}`.
    var helper_req: Request = DummyRequest(
        String("POST"),
        String("/submit"),
        drv_mem,
        pay_alloc,
    ).build()
    helper_req.max_render_bytes = 4096
    var h_resp = helper_req.html[_F0GreetingNode](
        _F0GreetingNode(String("Direct"), String("Helper")),
        status_code=UInt16(201),
    )
    assert_equal(h_resp.status_code, UInt16(201))
    assert_equal(h_resp.content_type, String(MER_CT_TEXT_HTML))
    assert_equal(
        _response_body_str(h_resp),
        '<section class="greeting"><h1>Direct</h1><p>Helper</p></section>',
    )
    _ = h_resp^

    var j_resp = helper_req.json[_F0ItemJson](
        _F0ItemJson(Int64(9), String("DirectJson"), True),
        status_code=UInt16(202),
    )
    assert_equal(j_resp.status_code, UInt16(202))
    assert_equal(j_resp.content_type, String(MER_CT_APPLICATION_JSON))
    assert_equal(
        _response_body_str(j_resp),
        '{"id":9,"title":"DirectJson","published":true}',
    )
    _ = j_resp^

    var redir = helper_req.redirect(
        String("/dashboard"), status_code=UInt16(302)
    )
    assert_equal(redir.status_code, UInt16(302))
    assert_equal(redir.location, "/dashboard")
    assert_true(_header_eq(redir, "location", String("/dashboard")))
    _ = redir^

    var see = helper_req.see_other(String("/login"))
    assert_equal(see.status_code, UInt16(303))
    assert_equal(see.location, "/login")
    assert_true(_header_eq(see, "location", String("/login")))
    _ = see^
    _ = helper_req^

    var form = MerFormParams.decode_url_encoded_static(
        "user=ada&password=s3cr3t%21&note=hello+world", pay_alloc
    )
    assert_equal(form.get_string("user").or_else(String("")), "ada")
    assert_false(Bool(form.get_string("missing")))
    assert_equal(form.require_string("note"), "hello world")
    var secret = form.extract_secret("password", pay_alloc)
    assert_equal(secret.byte_len(), 7)
    assert_equal(secret.copy_to_string(), "s3cr3t!")
    _ = secret^
    _ = form^

    _ = shared_svcs^
    _ = asgi_rt^
    _ = pay_alloc^
    _ = rust_alloc^
    _ = ctrl_mem^
    _ = cln_mem^
    _ = drv_mem^


def test_html_and_json_writable_direct_view_bindings() raises:
    var limits = _F0_DIRECT_VIEW_CFG.limits[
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
    _run_f0_direct_view_checks(segs, plan)
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 6. Phase F0 Automatic Traversal, ACL SecurityPolicy & CSRF Dispatch
# ---------------------------------------------------------------------------


struct _F0DocNode(AclProvider, Copyable, Locatable, Movable, SyncTraversable):
    var name: String
    var lineage: List[String]

    def __init__(out self, name: String, var lineage: List[String]):
        self.name = name.copy()
        self.lineage = lineage^

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.lineage = copy.lineage.copy()

    def resource_name(self) -> String:
        return self.name.copy()

    def has_parent(self) -> Bool:
        return len(self.lineage) > 0

    def parent_path(self) -> List[String]:
        var out = List[String]()
        var n = len(self.lineage)
        if n <= 1:
            return out^
        for i in range(n - 1):
            out.append(self.lineage[i].copy())
        return out^

    def resource_acl(self) -> List[MerAclAce]:
        var acl = List[MerAclAce]()
        if self.name == "admin":
            acl.append(MerAclAce.allow_static("role:admin", "view"))
            acl.append(MerAclAce.allow_static("role:admin", "edit"))
            acl.append(MerAclAce.deny_all())
        elif self.name == "docs":
            acl.append(MerAclAce.allow_static(Everyone, "view"))
        else:
            acl.append(MerAclAce.allow_static(Everyone, "view"))
            acl.append(MerAclAce.allow_static("role:editor", "edit"))
        return acl^

    def lookup_child(self, segment: String) -> Optional[Self]:
        if len(self.lineage) == 0 and (segment == "docs" or segment == "admin"):
            var next_lineage = List[String]()
            next_lineage.append(segment.copy())
            return Self(segment, next_lineage^)
        return None


struct _F0SyncRootFactory(MerSyncCallableRootFactory):
    @staticmethod
    def traverse_request(
        mut req: MerRequest,
    ) raises MerError[NoneType]:
        var maybe_path = extract_hybrid_traverse_path_from_request[NoneType](
            StaticString(""), req
        )
        var trav_path = maybe_path.or_else(req.path())
        var root = _F0DocNode(String(""), List[String]())
        var res = traverse_sync[_F0DocNode, NoneType](
            root, trav_path, req.construction_memory()
        )
        apply_traversal_to_request(res, req)


struct _F0EffectRootFactory(MerEffectCallableRootFactory):
    comptime Err = NoneType
    comptime Env = CoreEnv

    @staticmethod
    def traverse_request(
        var req: MerRequest,
    ) -> Effect[MerRequest, MerError[Self.Err], Self.Env]:
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        try:
            c = req.effect_construction[Self.Err, Self.Env]()
        except mem_err:
            _ = req^
            return Effect[MerRequest, MerError[Self.Err], Self.Env].refused(
                mem_err^, mer_on_memory_error[Self.Err]
            )
        try:
            _F0SyncRootFactory.traverse_request(req)
        except err:
            _ = req^
            return Effect[
                MerRequest, MerError[Self.Err], Self.Env
            ].from_result_once_with_storage(
                c,
                Outcome[MerRequest, MerError[Self.Err]].failure(err^),
            )
        return Effect[
            MerRequest, MerError[Self.Err], Self.Env
        ].from_result_once_with_storage(
            c,
            Outcome[MerRequest, MerError[Self.Err]].success(req^),
        )


struct _F0RoleSecurityPolicy(
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerSecurityPolicy,
    Movable,
    UnsafeAuditedCapture,
):
    comptime Err = NoneType
    comptime Env = CoreEnv
    comptime RememberCredential = NoneType

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    @staticmethod
    def identity(req: MerRequest) -> MerIdentity:
        var role_hdr = req.header("x-test-role")
        if case .some(ref role) = role_hdr:
            if role == "admin":
                var roles = List[String]()
                roles.append(String("admin"))
                roles.append(String("editor"))
                return MerIdentity.authenticated_user(
                    String("alice"), roles=roles^
                )
            if role == "editor":
                var roles = List[String]()
                roles.append(String("editor"))
                return MerIdentity.authenticated_user(
                    String("bob"), roles=roles^
                )
        return MerIdentity.anonymous()

    @staticmethod
    def authenticated_userid(req: MerRequest) -> Optional[String]:
        var ident = Self.identity(req)
        if case .some(ref uid) = ident.userid:
            return uid.copy()
        return None

    @staticmethod
    def permits(
        mut env: Self.Env,
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> Effect[MerPermissionResult, MerError[Self.Err], Self.Env]:
        var ident = (
            Self.identity(env.mer_request()) if env.has_request_state() else MerIdentity.anonymous()
        )
        var res = ACLHelper.permits(
            acl_lineage, ident.effective_principals(), permission
        )
        return env_succeed[MerPermissionResult, Self.Err, Self.Env](env, res^)

    @staticmethod
    def remember(
        mut env: Self.Env,
        var credential: Self.RememberCredential,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        _ = credential
        return env_succeed[MerAuthHeaders, Self.Err, Self.Env](
            env, MerAuthHeaders()
        )

    @staticmethod
    def forget(
        mut env: Self.Env,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        return env_succeed[MerAuthHeaders, Self.Err, Self.Env](
            env, MerAuthHeaders()
        )


def _f0_join_traversed(items: List[String]) -> String:
    var out = String("")
    for i in range(len(items)):
        if i > 0:
            out += "/"
        out += items[i]
    return out^


def _f0_trav_show_view(req: Request) -> Response:
    return Response(
        String("show:")
        + _f0_join_traversed(req.traversed)
        + String(":view=")
        + req.view_name
        + String(":lineage=")
        + String(len(req.context_acl_lineage))
    )


def _f0_trav_edit_view(req: Request) -> Response:
    return Response(
        String("edit:")
        + _f0_join_traversed(req.traversed)
        + String(":view=")
        + req.view_name
    )


def _f0_trav_save_view(req: Request) -> Response:
    return Response(
        String("saved:")
        + _f0_join_traversed(req.traversed)
        + String(":view=")
        + req.view_name
    )


def _f0_trav_forbidden_view(req: Request) -> Response:
    return Response(String("trav-403:") + req.path(), status_code=UInt16(403))


comptime _F0_SYNC_TRAV_CFG = (
    Configurator()
    .set_root_factory[_F0SyncRootFactory]()
    .set_security_policy[_F0RoleSecurityPolicy]()
    .add_route["wiki", "/wiki/*traverse", GET | POST]()
    .add_view[
        _f0_trav_show_view, route="wiki", method_mask=GET, permission="view"
    ]()
    .add_view[
        _f0_trav_edit_view,
        route="wiki",
        name="edit",
        method_mask=GET,
        permission="edit",
    ]()
    .add_view[
        _f0_trav_save_view,
        route="wiki",
        name="save",
        method_mask=POST,
        permission="edit",
        require_csrf=True,
    ]()
    .add_forbidden_view[_f0_trav_forbidden_view]()
    .commit()
)

comptime _F0_EFFECT_TRAV_CFG = (
    Configurator()
    .set_root_factory[_F0EffectRootFactory]()
    .set_security_policy[_F0RoleSecurityPolicy]()
    .add_route["wiki", "/wiki/*traverse", GET | POST]()
    .add_view[
        _f0_trav_show_view, route="wiki", method_mask=GET, permission="view"
    ]()
    .add_view[
        _f0_trav_edit_view,
        route="wiki",
        name="edit",
        method_mask=GET,
        permission="edit",
    ]()
    .add_view[
        _f0_trav_save_view,
        route="wiki",
        name="save",
        method_mask=POST,
        permission="edit",
        require_csrf=True,
    ]()
    .add_forbidden_view[_f0_trav_forbidden_view]()
    .commit()
)


def _dispatch_effect_trav_req(
    shared_svcs: CoreEnv.SharedServices,
    drv_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
    method: String,
    path: String,
    role: String = String(""),
    expected_csrf: String = String(""),
    supplied_csrf: String = String(""),
) raises -> MerResponse:
    var builder = DummyRequest(method, path, drv_mem, pay_alloc)
    if role.byte_length() > 0:
        builder = builder^.with_header(String("X-Test-Role"), role)
    if supplied_csrf.byte_length() > 0:
        builder = builder^.with_header(String("X-CSRF-Token"), supplied_csrf)
    var req: Request = builder^.build()
    req.max_render_bytes = 4096
    req.max_problem_bytes = 4096
    if expected_csrf.byte_length() > 0:
        req.expected_csrf_token = expected_csrf.copy()
    var cancel = RunCancellation.prepare(drv_mem)
    var env = CoreEnv(shared_svcs.try_clone(), cancel^, None)
    var prev = env.attach_request(req^)
    _ = prev^
    var eff = dispatch_configured_pipeline[
        type_of(_F0_EFFECT_TRAV_CFG), NoneType, CoreEnv
    ](env)
    var c = env_effect_construction[NoneType, CoreEnv](env)
    var wrapped = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, CoreEnv
    ](c, eff^)
    var exit = run_test_effect_exit(wrapped^, env^)
    return expect_exit_ok(exit^)


def _dispatch_sync_trav_req(
    shared_svcs: CoreEnv.SharedServices,
    drv_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
    method: String,
    path: String,
    role: String = String(""),
    expected_csrf: String = String(""),
    supplied_csrf: String = String(""),
) raises -> MerResponse:
    var builder = DummyRequest(method, path, drv_mem, pay_alloc)
    if role.byte_length() > 0:
        builder = builder^.with_header(String("X-Test-Role"), role)
    if supplied_csrf.byte_length() > 0:
        builder = builder^.with_header(String("X-CSRF-Token"), supplied_csrf)
    var req: Request = builder^.build()
    req.max_render_bytes = 4096
    req.max_problem_bytes = 4096
    if expected_csrf.byte_length() > 0:
        req.expected_csrf_token = expected_csrf.copy()
    var cancel = RunCancellation.prepare(drv_mem)
    var env = CoreEnv(shared_svcs.try_clone(), cancel^, None)
    var prev = env.attach_request(req^)
    _ = prev^
    var eff = dispatch_configured_pipeline[
        type_of(_F0_SYNC_TRAV_CFG), NoneType, CoreEnv
    ](env)
    var c = env_effect_construction[NoneType, CoreEnv](env)
    var wrapped = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, CoreEnv
    ](c, eff^)
    var exit = run_test_effect_exit(wrapped^, env^)
    return expect_exit_ok(exit^)


def _run_f0_traversal_acl_csrf_checks(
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

    # 1. Sync RootFactory: guest can view `/wiki/docs` (200), lineage length == 2.
    var r_docs = _dispatch_sync_trav_req(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/wiki/docs")
    )
    assert_equal(r_docs.status_code, UInt16(200))
    assert_equal(_response_body_str(r_docs), "show:docs:view=:lineage=2")
    _ = r_docs^

    # 2. Child `DENY_ALL` blocks guest & editor on `/wiki/admin` -> bound 403 forbidden view;
    #    admin role is permitted (200).
    var r_admin_guest = _dispatch_sync_trav_req(
        shared_svcs, drv_mem, pay_alloc, String("GET"), String("/wiki/admin")
    )
    assert_equal(r_admin_guest.status_code, UInt16(403))
    assert_equal(_response_body_str(r_admin_guest), "trav-403:/wiki/admin")
    _ = r_admin_guest^

    var r_admin_ok = _dispatch_sync_trav_req(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("GET"),
        String("/wiki/admin"),
        role=String("admin"),
    )
    assert_equal(r_admin_ok.status_code, UInt16(200))
    assert_equal(_response_body_str(r_admin_ok), "show:admin:view=:lineage=2")
    _ = r_admin_ok^

    # 3. `@@edit` dispatches by `view_name`: guest -> 403, editor -> 200 (inherited root ACE).
    var r_edit_guest = _dispatch_sync_trav_req(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("GET"),
        String("/wiki/docs/@@edit"),
    )
    assert_equal(r_edit_guest.status_code, UInt16(403))
    assert_equal(_response_body_str(r_edit_guest), "trav-403:/wiki/docs/@@edit")
    _ = r_edit_guest^

    var r_edit_editor = _dispatch_sync_trav_req(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("GET"),
        String("/wiki/docs/@@edit"),
        role=String("editor"),
    )
    assert_equal(r_edit_editor.status_code, UInt16(200))
    assert_equal(_response_body_str(r_edit_editor), "edit:docs:view=edit")
    _ = r_edit_editor^

    # 4. Automatic `require_csrf=True` on POST `/wiki/docs/@@save`:
    #    missing or wrong `X-CSRF-Token` -> 400 (`MerError.csrf_rejected` / Pyramid BadCSRFToken),
    #    matching token -> 200.
    var r_csrf_missing = _dispatch_sync_trav_req(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("POST"),
        String("/wiki/docs/@@save"),
        role=String("editor"),
        expected_csrf=String("tok-42"),
    )
    assert_equal(r_csrf_missing.status_code, UInt16(400))
    _ = r_csrf_missing^

    var r_csrf_wrong = _dispatch_sync_trav_req(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("POST"),
        String("/wiki/docs/@@save"),
        role=String("editor"),
        expected_csrf=String("tok-42"),
        supplied_csrf=String("wrong-tok"),
    )
    assert_equal(r_csrf_wrong.status_code, UInt16(400))
    _ = r_csrf_wrong^

    var r_csrf_ok = _dispatch_sync_trav_req(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("POST"),
        String("/wiki/docs/@@save"),
        role=String("editor"),
        expected_csrf=String("tok-42"),
        supplied_csrf=String("tok-42"),
    )
    assert_equal(r_csrf_ok.status_code, UInt16(200))
    assert_equal(_response_body_str(r_csrf_ok), "saved:docs:view=save")
    _ = r_csrf_ok^

    # 5. Async `MerEffectCallableRootFactory` enforces identical traversal, ACL, and CSRF.
    var r_eff_edit_guest = _dispatch_effect_trav_req(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("GET"),
        String("/wiki/docs/@@edit"),
    )
    assert_equal(r_eff_edit_guest.status_code, UInt16(403))
    assert_equal(
        _response_body_str(r_eff_edit_guest), "trav-403:/wiki/docs/@@edit"
    )
    _ = r_eff_edit_guest^

    var r_eff_edit_ok = _dispatch_effect_trav_req(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("GET"),
        String("/wiki/docs/@@edit"),
        role=String("editor"),
    )
    assert_equal(r_eff_edit_ok.status_code, UInt16(200))
    assert_equal(_response_body_str(r_eff_edit_ok), "edit:docs:view=edit")
    _ = r_eff_edit_ok^

    var r_eff_csrf_ok = _dispatch_effect_trav_req(
        shared_svcs,
        drv_mem,
        pay_alloc,
        String("POST"),
        String("/wiki/docs/@@save"),
        role=String("editor"),
        expected_csrf=String("tok-99"),
        supplied_csrf=String("tok-99"),
    )
    assert_equal(r_eff_csrf_ok.status_code, UInt16(200))
    assert_equal(_response_body_str(r_eff_csrf_ok), "saved:docs:view=save")
    _ = r_eff_csrf_ok^

    _ = shared_svcs^
    _ = asgi_rt^
    _ = pay_alloc^
    _ = rust_alloc^
    _ = ctrl_mem^
    _ = cln_mem^
    _ = drv_mem^


def test_automatic_traversal_acl_and_csrf_dispatch() raises:
    assert_equal(_F0_SYNC_TRAV_CFG.tween_count(), 0)
    assert_equal(_F0_EFFECT_TRAV_CFG.tween_count(), 0)
    var limits = _F0_SYNC_TRAV_CFG.limits[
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
    _run_f0_traversal_acl_csrf_checks(segs, plan)
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^


# ---------------------------------------------------------------------------
# 7. Phase F0 `with_app_state[T]`, `ServerLimits` Layout & `make_server` Hooks
# ---------------------------------------------------------------------------


@fieldwise_init
struct _F0AppState(Movable, UnsafeAuditedCapture):
    var label: String
    var revision: Int64
    var buckets: Array[UInt64, 32]

    @staticmethod
    def audit_capture():
        pass


comptime _F0StateEnv = MerEnv[MER_EXT_NONE, AppState=_F0AppState]


def _f0_read_state_step(
    _cap: NoneType, var _unit: NoneType, mut env: _F0StateEnv
) -> Effect[Response, MerError[NoneType], _F0StateEnv]:
    _ = _cap
    _ = _unit
    var text = (
        env.app_state().label + String(":") + String(env.app_state().revision)
    )
    var c: EffectConstruction[MerError[NoneType], _F0StateEnv]
    try:
        c = EffectConstruction[MerError[NoneType], _F0StateEnv](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
    except mem_err:
        return Effect[Response, MerError[NoneType], _F0StateEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return Effect[
        Response, MerError[NoneType], _F0StateEnv
    ].from_result_once_with_storage(
        c, Outcome[Response, MerError[NoneType]].success(Response(text))
    )


def _f0_state_view(
    mut req: MerRequest,
) -> Effect[Response, MerError[NoneType], _F0StateEnv]:
    var c: EffectConstruction[MerError[NoneType], _F0StateEnv]
    try:
        c = req.effect_construction[NoneType, _F0StateEnv]()
    except mem_err:
        return Effect[Response, MerError[NoneType], _F0StateEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return req.succeed[NoneType, NoneType, _F0StateEnv](
        NoneType()
    ).flat_map_with_storage[NoneType, Response, _f0_read_state_step](
        c, NoneType()
    )


comptime _F0_STATE_CFG = (
    Configurator()
    .with_app_state[_F0AppState]()
    .add_route["state", "/state", GET]()
    .add_view[_f0_state_view, route="state"]()
    .commit()
)


def _f0_init_app_state(
    ctx: MerAppInitContext[MER_EXT_NONE],
) raises MerError[NoneType] -> _F0AppState:
    if ctx.max_render_bytes <= 0:
        raise MerError[NoneType].config(
            String("expected positive max_render_bytes in MerAppInitContext")
        )
    return _F0AppState(
        String("server-state"),
        Int64(99),
        Array[UInt64, 32](fill=UInt64(0)),
    )


def _f0_startup_effect(
    mut env: _F0StateEnv,
) -> Effect[NoneType, MerError[NoneType], _F0StateEnv]:
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[NoneType], _F0StateEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return Effect[NoneType, MerError[NoneType], _F0StateEnv].succeed[
        mer_on_memory_error[NoneType]
    ](NoneType(), mem)


def _f0_shutdown_effect(
    mut env: _F0StateEnv,
) -> Effect[NoneType, MerError[NoneType], _F0StateEnv]:
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[NoneType, MerError[NoneType], _F0StateEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return Effect[NoneType, MerError[NoneType], _F0StateEnv].succeed[
        mer_on_memory_error[NoneType]
    ](NoneType(), mem)


def _f0_teardown_report(report: MerTeardownReport):
    _ = report


def _f0_fast_sync(
    scope: AsgiScope,
    services: _F0StateEnv.SharedServices,
    mut reply: CAsgiQuickReply,
) -> Int32:
    _ = scope
    _ = services
    _ = reply
    return ASGI_PENDING


def _run_f0_app_state_checks(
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
    var svcs = _F0StateEnv.ServicesType(
        drv_mem.try_clone(),
        cln_mem.try_clone(),
        ctrl_mem.try_clone(),
        rust_alloc.try_clone(),
        pay_alloc.try_clone(),
        asgi_rt.try_clone(),
        clk^,
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        NoneType(),
        _F0AppState(
            String("cafe"),
            Int64(7),
            Array[UInt64, 32](fill=UInt64(1)),
        ),
        max_render_bytes=plan.max_render_bytes,
        max_problem_bytes=plan.max_problem_bytes,
    )
    var shared_svcs = _F0StateEnv.share_services(svcs^, ctrl_mem)

    var req = DummyRequest(
        String("GET"),
        String("/state"),
        drv_mem,
        pay_alloc,
    ).build()
    req.max_render_bytes = 4096
    req.max_problem_bytes = 4096
    var cancel = RunCancellation.prepare(drv_mem)
    var env = _F0StateEnv(shared_svcs.try_clone(), cancel^, None)
    assert_equal(env.app_state().label, "cafe")
    assert_equal(env.app_state().revision, Int64(7))
    assert_equal(env.app_state().buckets[0], UInt64(1))

    var prev = env.attach_request(req^)
    _ = prev^
    var eff = dispatch_configured_pipeline[
        type_of(_F0_STATE_CFG), NoneType, _F0StateEnv
    ](env)
    var c = env_effect_construction[NoneType, _F0StateEnv](env)
    var wrapped = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, _F0StateEnv
    ](c, eff^)
    var exit = run_test_effect_exit(wrapped^, env^)
    var resp = expect_exit_ok(exit^)
    assert_equal(resp.status_code, UInt16(200))
    assert_equal(_response_body_str(resp), "cafe:7")
    _ = resp^

    _ = shared_svcs^
    _ = asgi_rt^
    _ = pay_alloc^
    _ = rust_alloc^
    _ = ctrl_mem^
    _ = cln_mem^
    _ = drv_mem^


def test_app_state_and_lifecycle_hooks_server_limits() raises:
    comptime assert _F0_STATE_CFG.AppStateType == _F0AppState
    comptime assert _F0_STATE_CFG.Env == _F0StateEnv

    var limits = _F0_STATE_CFG.limits[
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=4,
        max_response_headers=16,
        drain_timeout_ms=1000,
    )
    var plan = limits.resolve_plan()
    assert_true(
        MemoryLayout.of[_F0StateEnv.ServicesType]().size()
        > MemoryLayout.of[CoreEnv.ServicesType]().size()
    )
    assert_true(
        plan.segment_plan.slots.control_slot_bytes
        >= MemoryLayout.of[_F0StateEnv.ServicesType]().size()
    )

    var segs, sealed = carve_mer_segments[MER_EXT_NONE](plan.segment_plan)
    _run_f0_app_state_checks(segs, plan)
    assert_equal(check_mer_zero_leaks[MER_EXT_NONE](segs), 0)
    _ = segs^
    _ = sealed^

    var app = _F0_STATE_CFG.make_asgi_app()
    var srv_limits = _F0_STATE_CFG.limits[
        memory=104 * MB,
        server_pct=80,
        app_pct=20,
    ](
        max_concurrency=4,
        max_response_headers=16,
        drain_timeout_ms=1000,
    )
    var srv = make_server[
        InitAppState=_f0_init_app_state,
        OnStartupEffect=_f0_startup_effect,
        OnShutdownEffect=_f0_shutdown_effect,
        OnTeardownReport=_f0_teardown_report,
    ]("127.0.0.1", 0, app^, srv_limits^).with_fast_sync[_f0_fast_sync]()
    assert_equal(srv.bind_address, "127.0.0.1:0")
    assert_true(srv._fast_sync_addr != c_size_t(0))
    _ = srv^


# ---------------------------------------------------------------------------
# 8. Addendum 5: Permissions, Explicit Tweens, `mer_retry` + `mer_tm`,
#    Turso Native MVCC `SqlLimits`, and Pyramid/Alembic `parse_mer_cli_args`
# ---------------------------------------------------------------------------


struct _Add5RetryPolicy(MerRetryPolicy):
    comptime Err = NoneType
    comptime ATTEMPTS = 3

    @staticmethod
    def is_retryable(err: MerError[Self.Err]) -> Bool:
        return err.is_sql_retryable_conflict()


struct _Add5TmPolicy(MerTmPolicy):
    comptime TX_MODE = SqlTransactionMode.concurrent

    @staticmethod
    def activate_hook(req: MerRequest) -> Bool:
        return req.path() != "/health"

    @staticmethod
    def commit_veto(req: MerRequest, resp: MerResponse) -> Bool:
        _ = req.is_live()
        return resp.status_code >= UInt16(400)


comptime _Add5SqlEnv = MerEnv[MER_EXT_SQL]

comptime _ADD5_IMPLICIT_CFG = (
    Configurator()
    .include["sql"](mer_sql())
    .include["retry"](mer_retry[_Add5RetryPolicy, _Add5SqlEnv]())
    .include["tm"](mer_tm[_Add5TmPolicy, NoneType, _Add5SqlEnv]())
    .set_security_policy[AllowAllSecurityPolicy[NoneType, _Add5SqlEnv]]()
    .add_permission["read"]()
    .add_permission["write"]()
    .set_default_permission["read"]()
    .add_route["pub_health", "/health", GET]()
    .add_route["doc_read", "/docs", GET]()
    .add_route["doc_write", "/docs", POST]()
    .add_view[
        _erg_sync_read_view,
        route="pub_health",
        permission=NO_PERMISSION_REQUIRED,
    ]()
    .add_view[_erg_sync_read_view, route="doc_read"]()
    .add_view[_erg_sync_read_view, route="doc_write", permission="write"]()
    .commit()
)

comptime _ADD5_EXPLICIT_CFG = (
    Configurator()
    .include["sql"](mer_sql())
    .include["retry"](mer_retry[_Add5RetryPolicy, _Add5SqlEnv]())
    .include["tm"](mer_tm[_Add5TmPolicy, NoneType, _Add5SqlEnv]())
    .set_explicit_tweens["mer.retry, mer.tm, EXCVIEW"]()
    .set_security_policy[AllowAllSecurityPolicy[NoneType, _Add5SqlEnv]]()
    .add_permission["read"]()
    .set_default_permission["read"]()
    .add_route["doc_read", "/docs", GET]()
    .add_view[_erg_sync_read_view, route="doc_read"]()
    .commit()
)


def test_addendum5_permissions_explicit_tweens_retry_tm_and_mvcc_sql_limits() raises:
    # 1. Implicit topological ordering places `mer.retry` outer of `mer.tm`.
    comptime ImplIntro = type_of(_ADD5_IMPLICIT_CFG).Introspector
    assert_equal(ImplIntro.permission_count(), 2)
    assert_equal(String(ImplIntro.default_permission()), "read")
    assert_false(ImplIntro.uses_explicit_tweens())
    assert_equal(ImplIntro.tween_count(), 2)
    var impl_tweens = ImplIntro.effective_tween_names()
    assert_equal(len(impl_tweens), 2)
    assert_equal(impl_tweens[0], String(MER_RETRY_TWEEN_NAME))
    assert_equal(impl_tweens[1], String(MER_TM_TWEEN_NAME))

    # 2. Explicit Pyramid tween ordering via `set_explicit_tweens[...]`.
    comptime ExpIntro = type_of(_ADD5_EXPLICIT_CFG).Introspector
    assert_equal(ExpIntro.permission_count(), 1)
    assert_equal(String(ExpIntro.default_permission()), "read")
    assert_true(ExpIntro.uses_explicit_tweens())
    var exp_tweens = ExpIntro.effective_tween_names()
    assert_equal(len(exp_tweens), 3)
    assert_equal(exp_tweens[0], String(MER_RETRY_TWEEN_NAME))
    assert_equal(exp_tweens[1], String(MER_TM_TWEEN_NAME))
    assert_equal(exp_tweens[2], String(TWEEN_EXCVIEW))

    # 3. Turso native MVCC `SqlLimits(..., mvcc=True)` propagates through `make_server`
    #    and carves `MerSqlSeg` cleanly with 0 leaked bytes.
    var mvcc_app = _ADD5_IMPLICIT_CFG.make_asgi_app()
    var mvcc_limits = _ADD5_IMPLICIT_CFG.limits[
        memory=200 * MB,
        server_pct=50,
        app_pct=20,
        sql_pct=30,
    ](
        max_concurrency=4,
        max_response_headers=16,
        drain_timeout_ms=1000,
        sql=SqlLimits(
            db_path=String(":memory:"),
            max_connections=2,
            max_sessions=2,
            max_rows_per_query=16,
            max_row_bytes=256,
            max_prepared_statements=4,
            mvcc=True,
        ),
    )
    var mvcc_srv = make_server("127.0.0.1", 0, mvcc_app^, mvcc_limits^)
    assert_true(mvcc_srv.sql_mvcc)
    assert_equal(mvcc_srv.sql_db_path, ":memory:")
    assert_true(Bool(mvcc_srv.plan.sql_budget))
    assert_true(
        required_root_bytes[MER_EXT_SQL](mvcc_srv.plan.segment_plan)
        <= 200 * MB
    )
    var segs, sealed = carve_mer_segments[MER_EXT_SQL](
        mvcc_srv.plan.segment_plan
    )
    assert_equal(check_mer_zero_leaks[MER_EXT_SQL](segs), 0)
    _ = segs^
    _ = sealed^
    _ = mvcc_srv^

    # Non-MVCC `SqlLimits(..., mvcc=False)` keeps `sql_mvcc == False`.
    var plain_app = _ADD5_IMPLICIT_CFG.make_asgi_app()
    var plain_limits = _ADD5_IMPLICIT_CFG.limits[
        memory=200 * MB,
        server_pct=50,
        app_pct=20,
        sql_pct=30,
    ](
        max_concurrency=4,
        max_response_headers=16,
        drain_timeout_ms=1000,
        sql=SqlLimits(
            db_path=String(":memory:"),
            max_connections=2,
            max_sessions=2,
            max_rows_per_query=16,
            max_row_bytes=256,
            max_prepared_statements=4,
            mvcc=False,
        ),
    )
    var plain_srv = make_server("127.0.0.1", 0, plain_app^, plain_limits^)
    assert_false(plain_srv.sql_mvcc)
    _ = plain_srv^


def test_parse_mer_cli_args_pyramid_alembic_subcommands() raises:
    # 1. Flag-only invocation defaults to `serve`.
    var a_default = List[String]()
    a_default.append(String("app"))
    a_default.append(String("--host"))
    a_default.append(String("0.0.0.0"))
    a_default.append(String("--port"))
    a_default.append(String("9090"))
    a_default.append(String("--db-path"))
    a_default.append(String("./cafe.db"))
    a_default.append(String("--auto-migrate"))
    var p_default = parse_mer_cli_args(a_default)
    assert_equal(p_default.command, MerCliCommand.serve)
    assert_equal(p_default.host, "0.0.0.0")
    assert_equal(p_default.port, 9090)
    assert_equal(p_default.db_path, "./cafe.db")
    assert_true(p_default.auto_migrate)

    # 2. Explicit `serve`.
    var a_serve = List[String]()
    a_serve.append(String("app"))
    a_serve.append(String("serve"))
    a_serve.append(String("--port"))
    a_serve.append(String("8081"))
    var p_serve = parse_mer_cli_args(a_serve)
    assert_equal(p_serve.command, MerCliCommand.serve)
    assert_equal(p_serve.port, 8081)
    assert_false(p_serve.auto_migrate)

    # 3. `migrate up`.
    var a_up = List[String]()
    a_up.append(String("app"))
    a_up.append(String("migrate"))
    a_up.append(String("up"))
    a_up.append(String("--db-path"))
    a_up.append(String("./prod.db"))
    var p_up = parse_mer_cli_args(a_up)
    assert_equal(p_up.command, MerCliCommand.migrate_up)
    assert_equal(p_up.db_path, "./prod.db")

    # 4. `migrate down --steps 2`.
    var a_down = List[String]()
    a_down.append(String("app"))
    a_down.append(String("migrate"))
    a_down.append(String("down"))
    a_down.append(String("--steps"))
    a_down.append(String("2"))
    var p_down = parse_mer_cli_args(a_down)
    assert_equal(p_down.command, MerCliCommand.migrate_down)
    assert_equal(p_down.steps, 2)

    # 5. `migrate status` & `migrate verify`.
    var a_status = List[String]()
    a_status.append(String("app"))
    a_status.append(String("migrate"))
    a_status.append(String("status"))
    assert_equal(
        parse_mer_cli_args(a_status).command, MerCliCommand.migrate_status
    )

    var a_verify = List[String]()
    a_verify.append(String("app"))
    a_verify.append(String("migrate"))
    a_verify.append(String("verify"))
    assert_equal(
        parse_mer_cli_args(a_verify).command, MerCliCommand.migrate_verify
    )

    # 6. `migrate recover` with all three operator recovery decisions.
    var a_rec_applied = List[String]()
    a_rec_applied.append(String("app"))
    a_rec_applied.append(String("migrate"))
    a_rec_applied.append(String("recover"))
    a_rec_applied.append(String("--mark-applied"))
    var p_rec_applied = parse_mer_cli_args(a_rec_applied)
    assert_equal(p_rec_applied.command, MerCliCommand.migrate_recover)
    assert_equal(p_rec_applied.recovery_decision, RecoveryDecision.step_applied)

    var a_rec_rolled = List[String]()
    a_rec_rolled.append(String("app"))
    a_rec_rolled.append(String("migrate"))
    a_rec_rolled.append(String("recover"))
    a_rec_rolled.append(String("--mark-rolled-back"))
    var p_rec_rolled = parse_mer_cli_args(a_rec_rolled)
    assert_equal(p_rec_rolled.command, MerCliCommand.migrate_recover)
    assert_equal(
        p_rec_rolled.recovery_decision, RecoveryDecision.step_not_applied
    )

    var a_rec_abort = List[String]()
    a_rec_abort.append(String("app"))
    a_rec_abort.append(String("migrate"))
    a_rec_abort.append(String("recover"))
    a_rec_abort.append(String("--abort"))
    var p_rec_abort = parse_mer_cli_args(a_rec_abort)
    assert_equal(p_rec_abort.command, MerCliCommand.migrate_recover)
    assert_equal(p_rec_abort.recovery_decision, RecoveryDecision.abort)

    # 7. `seed` & `help`.
    var a_seed = List[String]()
    a_seed.append(String("app"))
    a_seed.append(String("seed"))
    a_seed.append(String("--db-path"))
    a_seed.append(String("./seed.db"))
    var p_seed = parse_mer_cli_args(a_seed)
    assert_equal(p_seed.command, MerCliCommand.seed)
    assert_equal(p_seed.db_path, "./seed.db")

    var a_help = List[String]()
    a_help.append(String("app"))
    a_help.append(String("--help"))
    assert_equal(parse_mer_cli_args(a_help).command, MerCliCommand.help)

    # 8. Unknown migrate subcommand rejected strictly.
    var bad_migrate = List[String]()
    bad_migrate.append(String("app"))
    bad_migrate.append(String("migrate"))
    bad_migrate.append(String("bogus"))
    var saw_bad_sub = False
    try:
        _ = parse_mer_cli_args(bad_migrate)
    except:
        saw_bad_sub = True
    assert_true(saw_bad_sub)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
