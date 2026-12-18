"""Pure-Mojo Phase 8 unit tests for `@mpkgs/mer` zero-socket testing harness (`mer.testing`).

Links with ZERO Rust archives (`isPureCoreTest` in `build.zig`):
1. `MerDummyMemory` (exact mathematical root-byte calculation, `with_root_bytes`, invalid layout
   refusal with zero silent clamps), `DummyTestEnv`, `DummyRequest` fluent builders,
   `make_dummy_request`, `dummy_matchdict`, bounded dummy body reading via `run_test_effect_exit`,
   and `assert_zero_leaks() == 0`.
2. `DummyResource` nested 4-level tree (`add_child` bottom-up & top-down `parent_segments`
   propagation, `add_child_named`, `add_ace`, `set_attr`/`get_attr`, `remove_child`,
   `lookup_child`, `Equatable`, `Writable`), `traverse_sync` (deep path, missing child ->
   `view_name`/`subpath`, `@@` explicit view selector, `X-VHM-Root` + `resource_path`),
   `find_resource`, `lineage`, `find_root`, and `inside`.
3. `DummySecurityPolicy` in permissive, restrictive, and `ACLHelper` lineage modes over the
   traversed `DummyResource` tree, plus `remember`/`forget` stamping observable
   `X-Dummy-Remember` / `X-Dummy-Forget` headers on `MerResponse`.
4. End-to-end `MerTestHarness` (`test_config`) executing a multi-route, compile-time-verified
   `TweenPipelineWithExcview`, view, custom `MerRenderer` + `BeforeRender` globals,
   `NewRequest` & `NewResponse` subscribers, `MerResponseDraft` merge, and `MerCallbackQueue`
   (FIFO response callbacks + unconditional `effect.ensuring` finished callbacks) with
   `check_zero_leaks() == 0`.
5. `excview_tween` recovery (`invoke_handler` raw failure vs `invoke_with_excview` 404 & 500
   detail redaction vs `invoke_with_excview_sync` vs `invoke_with_excview_resolver` vs
   `TweenPipelineWithExcview` outer-tween observation vs `invoke_outcome` / `MerTestFailurePolicy`)
   with `check_zero_leaks() == 0`.
"""

from std.collections.string import StringSpan
from std.testing import assert_equal, assert_false, assert_true
from effect import CACHE_LINE_ALIGNMENT, Effect, MemoryError, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import ASGI_METHOD_GET
from mer.config import (
    HasMerRequest,
    NO_PERMISSION_REQUIRED,
    env_effect_construction,
    env_fail,
    env_succeed,
)
from mer.configurator import Configurator
from mer.events import (
    ApplicationCreatedEvent,
    BeforeRenderEvent,
    EVENT_APPLICATION_CREATED,
    EVENT_BEFORE_RENDER,
    EVENT_NEW_REQUEST,
    EVENT_NEW_RESPONSE,
    MerCallbackQueue,
    MerRenderGlobals,
    MerSubscriberRegistry,
    NewRequestEvent,
    NewResponseEvent,
)
from mer.http import (
    HttpError,
    MER_BODY_BYTES,
    MER_CT_TEXT_PLAIN,
    MerCookie,
    MerError,
    MerHeader,
    MerRequest,
    MerResponse,
)
from mer.renderers import (
    MerRenderer,
    render_string_response,
    render_to_response_effect,
    render_to_response_for_config,
)
from mer.security import (
    Authenticated,
    DENY_ALL,
    Everyone,
    MerAclAce,
    MerSecurityPolicy,
)
from mer.testing import (
    DUMMY_FORGET_HEADER,
    DUMMY_FORGET_VALUE,
    DUMMY_REMEMBER_HEADER,
    DummyAclSecurityPolicy,
    DummyRequest,
    DummyResource,
    DummySecurityPolicy,
    DummyTestEnv,
    MerDummyMemory,
    MerTestFailurePolicy,
    MerTestHarness,
    dummy_matchdict,
    expect_exit_ok,
    make_dummy_request,
    make_dummy_request_from_memory,
    read_trace_entries,
    run_test_effect,
    run_test_effect_exit,
    test_config,
)
from mer.traversal import (
    find_resource,
    find_root,
    inside,
    lineage,
    resource_path,
    traverse_sync,
)
from mer.tweens import (
    EXCVIEW,
    INGRESS,
    MAIN,
    TweenOrder2,
    TweenPipelineWithExcview,
    assert_tween_pipeline_matches_config,
    excview_tween,
)
from mer.views import MerEnvHandler


# ---------------------------------------------------------------------------
# Pure Helpers & Shared Test Fixtures (0 Rust FFI, 0 Global Mutable State)
# ---------------------------------------------------------------------------


def _response_body_str(resp: MerResponse) -> String:
    if case .some(ref body) = resp.body_bytes:
        return body.to_utf8_string()
    return resp.body_text.copy()


def _set_header_in_place(mut resp: MerResponse, name: String, value: String):
    var kept = List[MerHeader]()
    for i in range(len(resp.headers)):
        if not resp.headers[i].name_equals_str(name):
            kept.append(resp.headers[i].copy())
    kept.append(MerHeader(name, value))
    resp.headers = kept^


def _header_eq(resp: MerResponse, name: StaticString, expected: String) -> Bool:
    var maybe = resp.header(name)
    if case .some(ref val) = maybe:
        return val == expected
    return False


def _opt_str_eq(opt: Optional[String], expected: String) -> Bool:
    if case .some(ref val) = opt:
        return val == expected
    return False


# Compile-time view markers for route/view introspection registration.
struct _HomeViewMarker:
    pass


struct _ArticleViewMarker:
    pass


# Custom pluggable renderer exercising `BeforeRender` globals inside `MerTestHarness`.
struct _BannerRenderer(
    Copyable, ImplicitlyCopyable, MerRenderer, Movable, UnsafeAuditedCapture
):
    comptime RendererName: StaticString = StaticString("banner")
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
        var prefix = String("[NO-BANNER]")
        var maybe_banner = globals.get(String("app_banner"))
        if case .some(ref b) = maybe_banner:
            prefix = b.copy()
        var text = prefix + String(" ") + value
        var resp = render_string_response(
            text,
            alloc,
            max_bytes,
            content_type=self.default_content_type(),
        )
        var maybe_rend = globals.get(String("seen_renderer"))
        if case .some(ref r) = maybe_rend:
            resp = resp^.set_header(String("X-Banner-Renderer"), r.copy())
        var maybe_route = globals.get(String("seen_route"))
        if case .some(ref rt) = maybe_route:
            resp = resp^.set_header(String("X-Banner-Route"), rt.copy())
        return resp^


# Lifecycle subscribers (stateless `thin` functions).
def _on_app_created(ev: ApplicationCreatedEvent):
    _ = ev.route_count


def _on_new_request(mut ev: NewRequestEvent, mut req: MerRequest):
    _ = ev.method
    req.response.set_header(String("X-NewReq-Subscriber"), String("seen"))
    if req.locale_name.byte_length() > 0:
        req.response.set_header(
            String("X-NewReq-Locale"), req.locale_name.copy()
        )


def _inject_banner_globals(mut ev: BeforeRenderEvent):
    ev.set(String("app_banner"), String("[MER-BANNER]"))
    ev.set(String("seen_renderer"), ev.renderer_name.copy())
    ev.set(String("seen_route"), ev.route_name.copy())


def _on_new_response(ev: NewResponseEvent, mut resp: MerResponse):
    var stamp = ev.route_name + String(":") + String(Int(ev.status_code))
    _set_header_in_place(resp, String("X-NewResp-Subscriber"), stamp)


# Request response & finished callbacks (stateless `thin` functions).
def _resp_cb_1(mut resp: MerResponse, mut env: DummyTestEnv):
    env.record_trace_static("resp_cb_1")
    _set_header_in_place(resp, String("X-Resp-Cb-Order"), String("cb1"))


def _resp_cb_2(mut resp: MerResponse, mut env: DummyTestEnv):
    env.record_trace_static("resp_cb_2")
    var prev = String("")
    var maybe = resp.header("x-resp-cb-order")
    if case .some(ref p) = maybe:
        prev = p.copy()
    _set_header_in_place(resp, String("X-Resp-Cb-Order"), prev + String(",cb2"))


def _fin_cb_1(mut env: DummyTestEnv):
    env.record_trace_static("fin_cb_1")


def _fin_cb_2(mut env: DummyTestEnv):
    env.record_trace_static("fin_cb_2")


# Live `MerRequestState` callbacks exercising `HasMerRequest` FIFO queues.
def _state_resp_cb_1(mut req: MerRequest, mut resp: MerResponse):
    _set_header_in_place(
        resp, String("X-State-Resp-Order"), req.path() + String(":cb1")
    )


def _state_resp_cb_2(mut req: MerRequest, mut resp: MerResponse):
    _ = req.is_live()
    var prev = String("")
    var maybe = resp.header("x-state-resp-order")
    if case .some(ref p) = maybe:
        prev = p.copy()
    _set_header_in_place(
        resp, String("X-State-Resp-Order"), prev + String(",cb2")
    )


def _state_fin_cb_noop(mut req: MerRequest):
    req.response.set_header(String("X-State-Finished"), String("ran"))


# Env-first lazy tweens (`outer` over EXCVIEW, `inner` under EXCVIEW).
def _stamp_outer_status_map(
    _unused: NoneType, var resp: MerResponse
) -> MerResponse:
    var status_text = String(Int(resp.status_code))
    return resp^.set_header(String("X-Outer-Observed-Status"), status_text)


def _outer_header_tween(
    mut env: DummyTestEnv,
    next: MerEnvHandler[NoneType, DummyTestEnv],
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.record_trace_static("outer_tween")
    var eff = next(env)
    try:
        var c = env_effect_construction[NoneType, DummyTestEnv](env)
        return eff^.map_with_storage[
            NoneType, MerResponse, _stamp_outer_status_map
        ](c, NoneType())
    except mem_err:
        _ = eff^
        return env_fail[MerResponse, NoneType, DummyTestEnv](
            env, MerError[NoneType].from_memory(mem_err)
        )


def _inner_trace_tween(
    mut env: DummyTestEnv,
    next: MerEnvHandler[NoneType, DummyTestEnv],
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.record_trace_static("inner_tween")
    env.mer_request().response.set_header(
        String("X-Inner-Tween"), String("applied")
    )
    return next(env)


# Pure handlers for multi-route & exception recovery testing.
def _home_handler(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    return req.succeed[MerResponse, NoneType, DummyTestEnv](
        MerResponse.text(String("welcome-home"))
    )


def _article_view_handler(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    var slug = String("unknown")
    var opt_slug = dummy_matchdict(req, "slug")
    if case .some(ref s) = opt_slug:
        slug = s.copy()
    var art_id = String("0")
    var opt_id = dummy_matchdict(req, "id")
    if case .some(ref i) = opt_id:
        art_id = i.copy()

    req.response.set_status(UInt16(201))
    req.response.set_header(String("X-Article-Slug"), slug.copy())
    req.response.set_cookie(MerCookie.create(String("viewed"), art_id.copy()))

    var local_subs = MerSubscriberRegistry()
    local_subs.add_before_render(_inject_banner_globals)

    var payload = (
        String("article:")
        + slug
        + String("#")
        + art_id
        + String(" (locale=")
        + req.locale_name
        + String(")")
    )
    return render_to_response_effect[_BannerRenderer, NoneType, DummyTestEnv](
        _BannerRenderer(),
        payload,
        req,
        local_subs,
        512,
        context_kind=String("ArticleResource"),
    )


def _article_env_handler(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    return _article_view_handler(env.mer_request())


def _direct_env_handler(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    var path = env.mer_request().path()
    env.record_trace(String("env_handler:") + path)
    return env_succeed[MerResponse, NoneType, DummyTestEnv](
        env,
        MerResponse.text(String("env-ok:") + path).set_header(
            String("X-Env-Handler"), String("live")
        ),
    )


def _missing_404_handler(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    return req.fail[MerResponse, NoneType, DummyTestEnv](
        MerError[NoneType].http(HttpError.not_found(String("article missing")))
    )


def _missing_404_env_handler(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    return _missing_404_handler(env.mer_request())


def _secret_500_handler(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    return req.fail[MerResponse, NoneType, DummyTestEnv](
        MerError[NoneType].http(
            HttpError.internal_server_error(String("db-password-secret"))
        )
    )


def _forbidden_403_handler(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    return req.fail[MerResponse, NoneType, DummyTestEnv](
        MerError[NoneType].forbidden(String("admin role required"))
    )


def _sync_403_recovery(var err: MerError[NoneType]) -> MerResponse:
    var detail = err.detail_message()
    _ = err^
    return MerResponse.text(
        String("custom-forbidden:") + detail,
        status_code=UInt16(403),
    ).set_header(String("X-Recovered-By"), String("sync-excview"))


def _effect_404_resolver(
    mut env: DummyTestEnv,
    var err: MerError[NoneType],
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    var path = env.mer_request().path()
    var loc = env.mer_request().locale_name.copy()
    var entry = String("resolver:") + path + String(":") + loc
    env.record_trace(entry)
    var detail = err.detail_message()
    _ = err^
    var resp = MerResponse.text(
        String("resolved-404:") + path + String(":") + detail,
        status_code=UInt16(404),
    ).set_header(String("X-Recovered-By"), String("effect-resolver"))
    return env_succeed[MerResponse, NoneType, DummyTestEnv](env, resp^)


# Shared committed Pyramid config for Tests 4, 5, and 6.
comptime _AppCfg = (
    Configurator()
    .set_security_policy[DummyAclSecurityPolicy[NoneType, DummyTestEnv]]()
    .add_renderer["banner", _BannerRenderer]()
    .add_tween["outer", _outer_header_tween, over=EXCVIEW, under=INGRESS]()
    .add_tween["inner", _inner_trace_tween, over=MAIN, under=EXCVIEW]()
    .add_route["home", "/", ASGI_METHOD_GET]()
    .add_route[
        "article", "/articles/{slug:[a-z0-9-]+}/{id:\\d+}", ASGI_METHOD_GET
    ]()
    .add_route["fail_missing", "/missing", ASGI_METHOD_GET]()
    .add_route["fail_boom", "/boom", ASGI_METHOD_GET]()
    .add_view[_HomeViewMarker, route="home", renderer="string"]()
    .add_view[_ArticleViewMarker, route="article", renderer="banner"]()
    .add_subscriber[EVENT_APPLICATION_CREATED, _on_app_created]()
    .add_subscriber[EVENT_NEW_REQUEST, _on_new_request]()
    .add_subscriber[EVENT_BEFORE_RENDER, _inject_banner_globals]()
    .add_subscriber[EVENT_NEW_RESPONSE, _on_new_response]()
    .commit()
)

comptime _ArticlePipeline = TweenPipelineWithExcview[
    NoneType,
    DummyTestEnv,
    _outer_header_tween,
    excview_tween[NoneType, DummyTestEnv],
    _inner_trace_tween,
    _article_env_handler,
]

comptime _Missing404Pipeline = TweenPipelineWithExcview[
    NoneType,
    DummyTestEnv,
    _outer_header_tween,
    excview_tween[NoneType, DummyTestEnv],
    _inner_trace_tween,
    _missing_404_env_handler,
]


# ---------------------------------------------------------------------------
# Test 1: `MerDummyMemory`, `DummyTestEnv`, `DummyRequest`, `make_dummy_request`
# ---------------------------------------------------------------------------


def test_dummy_memory_and_dummy_request_builders() raises:
    # 1. Exact root-byte computation & zero-clamp layout validation.
    var exact_root = MerDummyMemory.required_root_bytes(
        control_slots=64,
        control_slot_bytes=4096,
        payload_slots=16,
        payload_slot_bytes=4096,
        alignment=CACHE_LINE_ALIGNMENT,
    )
    assert_true(exact_root > 0)

    var saw_zero_slots_err = False
    try:
        _ = MerDummyMemory.required_root_bytes(0, 4096, 16, 4096)
    except err:
        saw_zero_slots_err = err.code == MemoryError.InvalidLayout
    assert_true(saw_zero_slots_err)

    var saw_bad_align_err = False
    try:
        _ = MerDummyMemory.required_root_bytes(16, 4096, 8, 4096, alignment=24)
    except err:
        saw_bad_align_err = err.code == MemoryError.InvalidLayout
    assert_true(saw_bad_align_err)

    var saw_undersized_root_err = False
    try:
        var too_small = MerDummyMemory.with_root_bytes(
            exact_root - 1, 64, 4096, 16, 4096
        )
        _ = too_small^
    except err:
        saw_undersized_root_err = err.code == MemoryError.ValueTooLarge
    assert_true(saw_undersized_root_err)

    # Exact-fit `with_root_bytes` succeeds with zero extra bytes needed.
    var mem = MerDummyMemory.with_root_bytes(
        exact_root, 64, 4096, 16, 4096, alignment=CACHE_LINE_ALIGNMENT
    )
    assert_equal(mem.total_committed_bytes(), exact_root)
    assert_equal(mem.assert_zero_leaks(), 0)

    # 2. `make_dummy_request` & `make_dummy_request_from_memory`.
    var plain_req = make_dummy_request(
        String("GET"),
        String("/health"),
        mem.control_memory(),
        mem.payload_allocator(),
        query_string=String("verbose=1"),
        scheme=String("https"),
        host=String("api.example.test"),
    )
    assert_false(plain_req.is_live())
    assert_equal(plain_req.method(), "GET")
    assert_equal(plain_req.path(), "/health")
    assert_equal(plain_req.query_string(), "verbose=1")
    assert_equal(plain_req.scheme(), "https")
    assert_equal(plain_req.host(), "api.example.test")
    _ = plain_req^

    var from_mem_req = make_dummy_request_from_memory(
        mem, String("POST"), String("/submit")
    )
    assert_equal(from_mem_req.method(), "POST")
    assert_equal(from_mem_req.path(), "/submit")
    _ = from_mem_req^

    # 3. Fluent `DummyRequest` builder covering every modifier.
    var req = (
        DummyRequest.from_memory(
            mem,
            String("POST"),
            String("/items/42"),
            query_string=String("format=full"),
            scheme=String("https"),
            host=String("shop.example.test"),
        )
        .with_header(String("X-Trace"), String("first"))
        .with_header(String("x-trace"), String("replaced"))
        .with_added_header(String("Accept"), String("text/plain"))
        .with_body_text(String("hello-regional-body"))
        .with_matchdict(String("item_id"), String("42"))
        .with_matched_route(UInt32(7), String("item_detail"))
        .with_locale(String("en-GB"))
        .with_nonce(String("nonce-abc123"))
        .with_principal(String("user:alice"))
        .with_client_host(String("127.0.0.1"))
        .with_raw_path(String("/items/42%20raw"))
        .with_override_renderer(String("banner"))
        .build()
    )
    assert_true(_opt_str_eq(req.header("x-trace"), String("replaced")))
    assert_true(_opt_str_eq(req.header("accept"), String("text/plain")))
    assert_true(_opt_str_eq(dummy_matchdict(req, "item_id"), String("42")))
    assert_equal(req.matched_route_name(), "item_detail")
    assert_equal(req.locale_name, "en-GB")
    assert_true(_opt_str_eq(req.nonce(), String("nonce-abc123")))
    assert_true(_opt_str_eq(req.principal_id, String("user:alice")))
    assert_equal(req.client_host(), "127.0.0.1")
    assert_equal(req.raw_path(), "/items/42%20raw")
    assert_equal(req.override_renderer, "banner")
    # Body allocation is actively held in the payload partition until `req` drops.
    assert_true(mem.payload_active_slots() > 0)

    # 4. Bounded dummy body read through `run_test_effect_exit` (success + overflow).
    var read_ok_exit = run_test_effect_exit(
        req.read_dummy_body_bounded[NoneType, DummyTestEnv](128), mem.make_env()
    )
    assert_true(read_ok_exit.is_success())
    var body_ok = expect_exit_ok(read_ok_exit^)
    var body_text = String(StringSpan(unsafe_from_utf8=body_ok.as_slice()))
    assert_equal(body_text, "hello-regional-body")
    _ = body_ok^

    var read_overflow_exit = run_test_effect_exit(
        req.read_dummy_body_bounded[NoneType, DummyTestEnv](4), mem.make_env()
    )
    assert_true(read_overflow_exit.is_failure())
    _ = read_overflow_exit^

    # Clear principal helper check.
    var anon_req = (
        DummyRequest.from_memory(mem, String("GET"), String("/anon"))
        .with_principal(String("temp"))
        .without_principal()
        .build()
    )
    assert_false(Bool(anon_req.principal_id))
    _ = anon_req^
    _ = req^

    assert_equal(mem.control_active_slots(), 0)
    assert_equal(mem.payload_active_slots(), 0)
    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


# ---------------------------------------------------------------------------
# Test 2: `DummyResource` Nested Tree & `traverse_sync`
# ---------------------------------------------------------------------------


def _build_sample_resource_tree() -> DummyResource:
    var intro = (
        DummyResource(String("intro"), kind=String("page"))
        .set_attr(String("title"), String("Getting Started"))
        .set_attr(String("lang"), String("en"))
    )
    var guides = (
        DummyResource(String("guides"), kind=String("section"))
        .set_attr(String("order"), String("1"))
        .add_child(intro^)
    )
    var docs = (
        DummyResource(String("docs"), kind=String("folder"))
        .add_ace(MerAclAce.allow(String("role:editor"), String("edit")))
        .add_child(guides^)
    )
    var admin = (
        DummyResource(String("admin"), kind=String("admin"))
        .add_ace(MerAclAce.allow_all(String("role:admin")))
        .add_ace(MerAclAce(DENY_ALL))
    )
    var changelog = DummyResource(
        String("ignored"), kind=String("page")
    ).set_attr(String("release"), String("1.0"))
    return (
        DummyResource.root(kind=String("site"))
        .add_ace(MerAclAce.allow_static(Everyone, StaticString("view")))
        .add_child(docs^)
        .add_child(admin^)
        .add_child_named(String("changelog"), changelog^)
    )


def test_dummy_resource_tree_and_traverse_sync() raises:
    var root = _build_sample_resource_tree()

    # 1. Verify automatic recursive `parent_segments` & `has_parent()` propagation.
    assert_equal(root.resource_name(), "")
    assert_false(root.has_parent())
    assert_equal(len(root.parent_path()), 0)
    assert_equal(root.child_count(), 3)
    assert_true(root.has_child(String("docs")))
    assert_true(root.has_child(String("admin")))
    assert_true(root.has_child(String("changelog")))

    var opt_docs = root.lookup_child(String("docs"))
    assert_true(Bool(opt_docs))
    var docs = opt_docs.take()
    assert_equal(docs.resource_name(), "docs")
    assert_true(docs.has_parent())
    assert_equal(len(docs.parent_path()), 0)

    var opt_guides = docs.lookup_child(String("guides"))
    assert_true(Bool(opt_guides))
    var guides = opt_guides.take()
    assert_equal(guides.resource_name(), "guides")
    assert_true(guides.has_parent())
    var gp = guides.parent_path()
    assert_equal(len(gp), 1)
    assert_equal(gp[0], "docs")

    var opt_intro = guides.lookup_child(String("intro"))
    assert_true(Bool(opt_intro))
    var intro = opt_intro.take()
    assert_equal(intro.resource_name(), "intro")
    assert_true(intro.has_parent())
    var ip = intro.parent_path()
    assert_equal(len(ip), 2)
    assert_equal(ip[0], "docs")
    assert_equal(ip[1], "guides")
    assert_true(
        _opt_str_eq(intro.get_attr(String("title")), String("Getting Started"))
    )
    assert_true(intro.has_attr(String("lang")))
    assert_false(intro.has_attr(String("missing")))

    # Equatable + Writable + top-down mutation (`push_child`, `remove_child`).
    var root_copy = root.copy()
    assert_true(root == root_copy)
    assert_true(root_copy.remove_child(String("changelog")))
    assert_false(root == root_copy)
    assert_false(root_copy.has_child(String("changelog")))
    assert_true(String(intro).byte_length() > 0)

    # 2. `traverse_sync`: deep full match (`/docs/guides/intro`).
    var tr_full = traverse_sync(root, String("/docs/guides/intro"))
    assert_equal(tr_full.context.resource_name(), "intro")
    assert_equal(tr_full.context.kind, "page")
    assert_equal(tr_full.view_name, "")
    assert_equal(len(tr_full.subpath), 0)
    assert_equal(len(tr_full.traversed), 3)
    assert_equal(tr_full.traversed[0], "docs")
    assert_equal(tr_full.traversed[1], "guides")
    assert_equal(tr_full.traversed[2], "intro")
    assert_equal(len(tr_full.lineage_acls), 4)

    # 3. `traverse_sync`: missing child stops traversal and populates `view_name` + `subpath`.
    var tr_view = traverse_sync(root, String("/docs/guides/intro/edit/raw"))
    assert_equal(tr_view.context.resource_name(), "intro")
    assert_equal(tr_view.view_name, "edit")
    assert_equal(len(tr_view.subpath), 1)
    assert_equal(tr_view.subpath[0], "raw")

    # 4. `traverse_sync`: explicit `@@` selector halts even though child `guides` exists!
    var tr_explicit = traverse_sync(root, String("/docs/@@guides/extra"))
    assert_equal(tr_explicit.context.resource_name(), "docs")
    assert_equal(tr_explicit.view_name, "guides")
    assert_equal(len(tr_explicit.subpath), 1)
    assert_equal(tr_explicit.subpath[0], "extra")

    # 5. `traverse_sync`: Virtual Host Monster (`vhm_root="/docs"`) + `resource_path`.
    var tr_vhm = traverse_sync(
        root, String("/guides/intro"), vhm_root=String("/docs")
    )
    assert_equal(tr_vhm.context.resource_name(), "intro")
    assert_true(tr_vhm.has_virtual_root())
    assert_equal(tr_vhm.virtual_root_path_string(), "/docs")
    assert_equal(
        resource_path(tr_vhm.traversed, tr_vhm.virtual_root_path),
        "/guides/intro/",
    )

    # 6. `find_resource`, `lineage` (child-to-root), `find_root`, and `inside`.
    var found, chain = find_resource(root, String("/docs/guides/intro"))
    assert_equal(found.resource_name(), "intro")
    assert_equal(len(chain), 4)
    var found_root = find_root(chain)
    assert_equal(found_root.kind, "site")

    var child_to_root = lineage(chain)
    assert_equal(len(child_to_root), 4)
    assert_equal(child_to_root[0].resource_name(), "intro")
    assert_equal(child_to_root[1].resource_name(), "guides")
    assert_equal(child_to_root[2].resource_name(), "docs")
    assert_equal(child_to_root[3].resource_name(), "")

    assert_true(inside(docs.full_path_segments(), intro.full_path_segments()))
    assert_false(inside(intro.full_path_segments(), docs.full_path_segments()))


# ---------------------------------------------------------------------------
# Test 3: `DummySecurityPolicy` (Permissive, Restrictive, ACLHelper, Remember/Forget)
# ---------------------------------------------------------------------------


def test_dummy_security_policy_modes_and_headers() raises:
    comptime assert conforms_to(
        DummyAclSecurityPolicy[NoneType, DummyTestEnv], MerSecurityPolicy
    )

    var mem = MerDummyMemory(
        control_slots=32,
        control_slot_bytes=4096,
        payload_slots=8,
        payload_slot_bytes=4096,
    )
    var req = make_dummy_request_from_memory(
        mem, String("GET"), String("/docs/guides/intro")
    )
    var root = _build_sample_resource_tree()
    var tr_intro = traverse_sync(root, String("/docs/guides/intro"))
    var tr_admin = traverse_sync(root, String("/admin"))

    # 1. Permissive mode (`permissive=True, use_acl=False`): permits even on denying `/admin`.
    var perm_policy = (
        DummySecurityPolicy.permissive_policy(userid=Optional(String("guest")))
        .with_principal(String("group:preview"))
    )
    assert_true(
        _opt_str_eq(perm_policy.authenticated_userid(req), String("guest"))
    )
    var perm_ident = perm_policy.identity(req)
    assert_true(perm_ident.is_authenticated())
    assert_true(perm_ident.has_principal(String(Everyone)))
    assert_true(perm_ident.has_principal(String(Authenticated)))
    assert_true(perm_ident.has_principal(String("guest")))
    assert_true(perm_ident.has_principal(String("group:preview")))
    assert_true(
        perm_policy.permits_traversal(
            req, tr_admin, String("delete")
        ).is_allowed()
    )

    # 2. Restrictive mode (`permissive=False, use_acl=False`): denies even allowed `"view"`.
    var rest_policy = DummySecurityPolicy.restrictive_policy()
    assert_false(Bool(rest_policy.authenticated_userid(req)))
    assert_false(rest_policy.identity(req).is_authenticated())
    assert_true(
        rest_policy.permits_traversal(req, tr_intro, String("view")).is_denied()
    )

    # 3. `ACLHelper` lineage mode (`use_acl=True`): full child-to-root evaluation!
    # 3a. Anonymous user: allowed `"view"` on `/docs/guides/intro` (inherited from `root`),
    #     denied `"edit"` on `/docs/guides/intro`, denied `"view"` on `/admin` (`DENY_ALL`).
    var anon_acl = DummySecurityPolicy.acl_policy()
    assert_true(
        anon_acl.permits_traversal(req, tr_intro, String("view")).is_allowed()
    )
    assert_true(
        anon_acl.permits_traversal(req, tr_intro, String("edit")).is_denied()
    )
    assert_true(
        anon_acl.permits_traversal(req, tr_admin, String("view")).is_denied()
    )

    # 3b. Authenticated editor: allowed `"view"` and `"edit"` on `/docs/guides/intro`
    #     (inherited from `docs`), still denied `"view"` on `/admin` (`DENY_ALL`).
    var editor_acl = (
        DummySecurityPolicy.acl_policy(userid=Optional(String("alice")))
        .with_role(String("editor"))
    )
    assert_true(
        editor_acl.permits_traversal(req, tr_intro, String("view")).is_allowed()
    )
    assert_true(
        editor_acl.permits_traversal(req, tr_intro, String("edit")).is_allowed()
    )
    assert_true(
        editor_acl.permits_traversal(
            req, tr_intro, String("delete")
        ).is_denied()
    )
    assert_true(
        editor_acl.permits_traversal(req, tr_admin, String("view")).is_denied()
    )

    # 3c. Authenticated admin: allowed `ALL_PERMISSIONS` on `/admin` via `role:admin`.
    var admin_acl = (
        DummySecurityPolicy.acl_policy(userid=Optional(String("super")))
        .with_role(String("admin"))
    )
    assert_true(
        admin_acl.permits_traversal(req, tr_admin, String("view")).is_allowed()
    )
    assert_true(
        admin_acl.permits_traversal(
            req, tr_admin, String("delete")
        ).is_allowed()
    )
    var opt_admin = root.lookup_child(String("admin"))
    assert_true(Bool(opt_admin))
    var admin_node = opt_admin.take()
    assert_true(
        admin_acl.permits_resource(
            req, admin_node, String("purge")
        ).is_allowed()
    )
    assert_true(
        editor_acl.permits_resource(
            req, admin_node, String("purge")
        ).is_denied()
    )

    # 4. Observable `remember` and `forget` response header stamping.
    var resp = MerResponse.text(String("session-ok"))
    editor_acl.remember(resp, String("alice"))
    assert_true(_header_eq(resp, DUMMY_REMEMBER_HEADER, String("alice")))
    editor_acl.remember(resp, String("bob"))
    assert_true(_header_eq(resp, DUMMY_REMEMBER_HEADER, String("bob")))
    editor_acl.forget(resp)
    assert_true(
        _header_eq(resp, DUMMY_FORGET_HEADER, String(DUMMY_FORGET_VALUE))
    )
    _ = resp^
    _ = req^

    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


# ---------------------------------------------------------------------------
# Test 4: End-to-End `MerTestHarness` (Routes, Tweens, Renderer, BeforeRender, Callbacks)
# ---------------------------------------------------------------------------


def test_harness_multi_route_tween_renderer_before_render_and_callbacks() raises:
    # Verify compile-time tween topological order (`INGRESS -> outer -> EXCVIEW -> inner -> MAIN`).
    assert_tween_pipeline_matches_config[
        type_of(_AppCfg), TweenOrder2["outer", "inner"]
    ]()

    # Construct harness via inferred `test_config(cfg, ...)` overload.
    var harness = test_config(
        _AppCfg,
        control_slots=256,
        control_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
    )
    assert_equal(harness.introspector().route_count(), 4)
    assert_equal(harness.introspector().view_count(), 2)
    assert_equal(harness.introspector().tween_count(), 2)

    harness.subscribers.add_application_created(_on_app_created)
    harness.subscribers.add_new_request(_on_new_request)
    harness.subscribers.add_before_render(_inject_banner_globals)
    harness.subscribers.add_new_response(_on_new_response)
    harness.notify_application_created()

    # 1. URL dispatch checks (match + captures, 404 miss, 405 Method Not Allowed).
    var probe_hit = harness.make_request(
        String("GET"), String("/articles/mojo-pyramid/42")
    )
    var m_hit = harness.dispatch_route(probe_hit)
    assert_true(m_hit.matched)
    assert_equal(m_hit.route_name, "article")
    assert_true(
        _opt_str_eq(dummy_matchdict(probe_hit, "slug"), String("mojo-pyramid"))
    )
    assert_true(_opt_str_eq(dummy_matchdict(probe_hit, "id"), String("42")))
    _ = probe_hit^

    var probe_miss = harness.make_request(
        String("GET"), String("/no-such-page")
    )
    var m_miss = harness.dispatch_route(probe_miss)
    assert_false(m_miss.matched)
    assert_false(m_miss.method_not_allowed)
    _ = probe_miss^

    var probe_405 = harness.make_request(
        String("POST"), String("/articles/mojo-pyramid/42")
    )
    var m_405 = harness.dispatch_route(probe_405)
    assert_false(m_405.matched)
    assert_true(m_405.method_not_allowed)
    assert_equal(m_405.allow_header(), "GET, HEAD")
    _ = probe_405^

    # 2. Full end-to-end env-first pipeline via `invoke_env_handler`: route dispatch ->
    #    NewRequest -> outer tween -> EXCVIEW -> inner tween -> article env handler ->
    #    custom `_BannerRenderer` + `BeforeRender` globals -> `req.response` draft merge ->
    #    outer tween status header -> NewResponse subscriber!
    var req = (
        harness.dummy_request(
            String("GET"), String("/articles/mojo-pyramid/42")
        )
        .with_locale(String("fr-FR"))
        .with_nonce(String("nonce-77"))
        .build()
    )
    var pipe_trace = harness.prepare_trace()
    var exit_ok = harness.invoke_env_handler[_ArticlePipeline.Handler](
        req^, Optional(pipe_trace.try_clone())
    )
    assert_true(exit_ok.is_success())

    var resp = expect_exit_ok(exit_ok^)
    assert_equal(resp.status_code, UInt16(201))
    assert_equal(resp.body_kind, MER_BODY_BYTES)
    assert_equal(
        _response_body_str(resp),
        "[MER-BANNER] article:mojo-pyramid#42 (locale=fr-FR)",
    )
    assert_true(_header_eq(resp, "x-banner-renderer", String("banner")))
    assert_true(_header_eq(resp, "x-banner-route", String("article")))
    assert_true(_header_eq(resp, "x-article-slug", String("mojo-pyramid")))
    assert_true(_header_eq(resp, "x-inner-tween", String("applied")))
    assert_true(_header_eq(resp, "x-outer-observed-status", String("201")))
    assert_true(_header_eq(resp, "x-newreq-subscriber", String("seen")))
    assert_true(_header_eq(resp, "x-newreq-locale", String("fr-FR")))
    assert_true(_header_eq(resp, "x-newresp-subscriber", String("article:201")))
    assert_equal(len(resp.cookies), 1)
    assert_equal(resp.cookies[0].name(), "viewed")
    assert_equal(resp.cookies[0].value(), "42")

    var pipe_entries = harness.read_trace(pipe_trace)
    assert_equal(len(pipe_entries), 2)
    assert_equal(pipe_entries[0], "outer_tween")
    assert_equal(pipe_entries[1], "inner_tween")
    _ = resp^
    _ = pipe_trace^

    # 2b. `MerCallbackQueue` success path: FIFO response callbacks + unconditional `ensuring`
    #     finished callbacks!
    var cb_req = (
        harness.dummy_request(
            String("GET"), String("/articles/mojo-pyramid/42")
        )
        .with_locale(String("fr-FR"))
        .build()
    )
    var cbs = MerCallbackQueue[DummyTestEnv]()
    cbs.add_response_callback(_resp_cb_1)
    cbs.add_response_callback(_resp_cb_2)
    cbs.add_finished_callback(_fin_cb_1)
    cbs.add_finished_callback(_fin_cb_2)

    var trace = harness.prepare_trace()
    var cb_exit_ok = harness.invoke_handler_with_callbacks[
        _article_view_handler
    ](cb_req, cbs^, Optional(trace.try_clone()))
    assert_true(cb_exit_ok.is_success())
    var cb_resp = expect_exit_ok(cb_exit_ok^)
    assert_true(_header_eq(cb_resp, "x-resp-cb-order", String("cb1,cb2")))
    assert_true(
        _header_eq(cb_resp, "x-newresp-subscriber", String("article:201"))
    )

    var ok_trace = harness.read_trace(trace)
    assert_equal(len(ok_trace), 4)
    assert_equal(ok_trace[0], "resp_cb_1")
    assert_equal(ok_trace[1], "resp_cb_2")
    assert_equal(ok_trace[2], "fin_cb_1")
    assert_equal(ok_trace[3], "fin_cb_2")

    _ = cb_resp^
    _ = cb_req^
    _ = trace^

    # 3. Failing handler with callbacks: response callbacks SKIPPED; `ensuring` finished
    #    callbacks MUST still run in exact FIFO order!
    var fail_req = harness.make_request(String("GET"), String("/missing"))
    var fail_cbs = MerCallbackQueue[DummyTestEnv]()
    fail_cbs.add_response_callback(_resp_cb_1)
    fail_cbs.add_finished_callback(_fin_cb_1)
    fail_cbs.add_finished_callback(_fin_cb_2)

    var fail_trace = harness.prepare_trace()
    var exit_fail = harness.invoke_handler_with_callbacks[_missing_404_handler](
        fail_req, fail_cbs^, Optional(fail_trace.try_clone())
    )
    assert_true(exit_fail.is_failure())
    _ = exit_fail^

    var fail_entries = read_trace_entries(fail_trace)
    assert_equal(len(fail_entries), 2)
    assert_equal(fail_entries[0], "fin_cb_1")
    assert_equal(fail_entries[1], "fin_cb_2")
    _ = fail_req^
    _ = fail_trace^

    # 4. Direct config-aware `BeforeRender` globals via `harness.subscribers` + `invoke_effect`.
    var cfg_req = harness.make_request(
        String("GET"), String("/articles/cfg-test/9")
    )
    _ = harness.dispatch_route(cfg_req)
    var rendered = render_to_response_for_config[type_of(_AppCfg), "banner"](
        _BannerRenderer(),
        String("direct-cfg-body"),
        cfg_req,
        harness.subscribers,
        512,
    )
    assert_equal(_response_body_str(rendered), "[MER-BANNER] direct-cfg-body")
    assert_true(_header_eq(rendered, "x-banner-renderer", String("banner")))
    assert_true(_header_eq(rendered, "x-banner-route", String("article")))
    _ = rendered^

    var direct_eff = render_to_response_effect[
        _BannerRenderer, NoneType, DummyTestEnv
    ](
        _BannerRenderer(),
        String("via-invoke-effect"),
        cfg_req,
        harness.subscribers,
        512,
    )
    var direct_exit = harness.invoke_effect(cfg_req, direct_eff^)
    assert_true(direct_exit.is_success())
    var direct_resp = expect_exit_ok(direct_exit^)
    assert_equal(
        _response_body_str(direct_resp), "[MER-BANNER] via-invoke-effect"
    )
    assert_true(
        _header_eq(direct_resp, "x-newresp-subscriber", String("article:200"))
    )
    _ = direct_resp^
    _ = cfg_req^

    # Every regional slot across both control and payload partitions is 100% reclaimed!
    assert_equal(harness.check_zero_leaks(), 0)
    _ = harness^


# ---------------------------------------------------------------------------
# Test 5: `excview_tween` Recovery & `MerTestFailurePolicy` / `invoke_outcome`
# ---------------------------------------------------------------------------


def test_harness_excview_recovery_and_failure_policy() raises:
    # Construct harness via explicit `MerDummyMemory` overload (`test_config[Cfg](mem^)`).
    var mem = MerDummyMemory(
        control_slots=256,
        control_slot_bytes=4096,
        payload_slots=16,
        payload_slot_bytes=4096,
    )
    var harness: MerTestHarness[type_of(_AppCfg), NoneType] = test_config[
        type_of(_AppCfg)
    ](mem^)
    harness.subscribers.add_new_request(_on_new_request)
    harness.subscribers.add_new_response(_on_new_response)

    # 1. Raw `invoke_handler` preserves expected 404 failure without recovery.
    var req_raw = harness.make_request(String("GET"), String("/missing"))
    var exit_raw = harness.invoke_handler[_missing_404_handler](req_raw)
    assert_true(exit_raw.is_failure())
    var saw_expected_404 = False
    try:
        var unexpected = exit_raw^.take()
        _ = unexpected^
    except reason:
        assert_true(reason.is_expected())
        try:
            var mer_err = reason^.take_expected()
            saw_expected_404 = (
                mer_err.is_not_found()
                and mer_err.to_http_error().status_code == UInt16(404)
            )
            _ = mer_err^
        except other:
            _ = other^
    assert_true(saw_expected_404)
    _ = req_raw^

    # 2. `invoke_with_excview` recovers 404, isolates stale pre-exception draft, notifies `NewResponse`.
    var req_404 = harness.make_request(String("GET"), String("/missing"))
    var exit_404 = harness.invoke_with_excview[_missing_404_handler](req_404^)
    assert_true(exit_404.is_success())
    var resp_404 = expect_exit_ok(exit_404^)
    assert_equal(resp_404.status_code, UInt16(404))
    assert_equal(_response_body_str(resp_404), "article missing")
    assert_false(resp_404.has_header("x-newreq-subscriber"))
    assert_true(
        _header_eq(resp_404, "x-newresp-subscriber", String("fail_missing:404"))
    )
    _ = resp_404^

    # 3. `invoke_with_excview` redacts secret internal details on HTTP 500!
    var req_500 = harness.make_request(String("GET"), String("/boom"))
    var exit_500 = harness.invoke_with_excview[_secret_500_handler](req_500^)
    assert_true(exit_500.is_success())
    var resp_500 = expect_exit_ok(exit_500^)
    assert_equal(resp_500.status_code, UInt16(500))
    assert_equal(_response_body_str(resp_500), "Internal Server Error")
    assert_true(
        _header_eq(resp_500, "x-newresp-subscriber", String("fail_boom:500"))
    )
    _ = resp_500^

    # 4. `invoke_with_excview_sync` applies custom sync exception recovery.
    var req_403 = harness.make_request(String("GET"), String("/missing"))
    var exit_403 = harness.invoke_with_excview_sync[
        _forbidden_403_handler, _sync_403_recovery
    ](req_403^)
    assert_true(exit_403.is_success())
    var resp_403 = expect_exit_ok(exit_403^)
    assert_equal(resp_403.status_code, UInt16(403))
    assert_equal(
        _response_body_str(resp_403), "custom-forbidden:admin role required"
    )
    assert_true(_header_eq(resp_403, "x-recovered-by", String("sync-excview")))
    _ = resp_403^

    # 5. `invoke_with_excview_resolver` runs lossless live-env `ExceptionResolverFn`
    #    preserving request attributes + `DummyTestEnv` trace.
    var req_res = (
        harness.dummy_request(String("GET"), String("/missing"))
        .with_locale(String("de-DE"))
        .build()
    )
    var res_trace = harness.prepare_trace()
    var exit_res = harness.invoke_with_excview_resolver[
        _missing_404_handler, _effect_404_resolver
    ](req_res^, Optional(res_trace.try_clone()))
    assert_true(exit_res.is_success())
    var resp_res = expect_exit_ok(exit_res^)
    assert_equal(resp_res.status_code, UInt16(404))
    assert_equal(
        _response_body_str(resp_res), "resolved-404:/missing:article missing"
    )
    assert_true(
        _header_eq(resp_res, "x-recovered-by", String("effect-resolver"))
    )
    var res_entries = harness.read_trace(res_trace)
    assert_equal(len(res_entries), 1)
    assert_equal(res_entries[0], "resolver:/missing:de-DE")
    _ = resp_res^
    _ = res_trace^

    # 6. `TweenPipelineWithExcview` via `invoke_env_handler`: outer tween observes excview-recovered 404!
    var req_pipe = harness.make_request(String("GET"), String("/missing"))
    var pipe_trace = harness.prepare_trace()
    var exit_pipe = harness.invoke_env_handler[_Missing404Pipeline.Handler](
        req_pipe^, Optional(pipe_trace.try_clone())
    )
    assert_true(exit_pipe.is_success())
    var resp_pipe = expect_exit_ok(exit_pipe^)
    assert_equal(resp_pipe.status_code, UInt16(404))
    assert_true(_header_eq(resp_pipe, "x-outer-observed-status", String("404")))
    assert_true(
        _header_eq(resp_pipe, "x-newresp-subscriber", String("fail_missing:404"))
    )
    var pipe_trace_entries = harness.read_trace(pipe_trace)
    assert_equal(len(pipe_trace_entries), 2)
    assert_equal(pipe_trace_entries[0], "outer_tween")
    assert_equal(pipe_trace_entries[1], "inner_tween")
    _ = resp_pipe^
    _ = pipe_trace^

    # 7. `invoke_outcome` & `MerTestFailurePolicy` (both success and failure paths).
    var req_home = harness.make_request(String("GET"), String("/"))
    var out_home = harness.invoke_outcome[_home_handler](req_home)
    assert_true(out_home.is_success())
    var resp_home = out_home^.take()
    assert_equal(resp_home.status_code, UInt16(200))
    assert_equal(_response_body_str(resp_home), "welcome-home")
    assert_true(
        _header_eq(resp_home, "x-newresp-subscriber", String("home:200"))
    )
    _ = resp_home^
    _ = req_home^

    var req_out_err = harness.make_request(String("GET"), String("/missing"))
    var out_err = harness.invoke_outcome[_missing_404_handler](req_out_err)
    assert_true(out_err.is_failure())
    var saw_outcome_404 = False
    try:
        var unexpected2 = out_err^.take()
        _ = unexpected2^
    except mer_err:
        saw_outcome_404 = mer_err.is_not_found()
        _ = mer_err^
    assert_true(saw_outcome_404)
    _ = req_out_err^

    # Direct `run_test_effect` & `MerTestFailurePolicy` verification.
    var direct_req = harness.make_request(String("GET"), String("/"))
    var direct_out = run_test_effect[MerResponse, NoneType, DummyTestEnv](
        _home_handler(direct_req), harness.memory.make_env()
    )
    assert_true(direct_out.is_success())
    var direct_home = direct_out^.take()
    assert_equal(_response_body_str(direct_home), "welcome-home")
    _ = direct_home^
    _ = direct_req^

    var policy = MerTestFailurePolicy[NoneType]()
    assert_equal(policy.interruption().to_http_error().status_code, UInt16(503))

    assert_equal(harness.check_zero_leaks(), 0)
    _ = harness^


# ---------------------------------------------------------------------------
# Test 6: `DummyTestEnv` (`HasMerRequest`), Subrequests, Live Callbacks & Effectful ACL Policy
# ---------------------------------------------------------------------------


def test_dummy_test_env_has_mer_request_subrequest_callbacks_and_acl_policy() raises:
    comptime assert conforms_to(DummyTestEnv, HasMerRequest)
    comptime assert conforms_to(
        DummyAclSecurityPolicy[NoneType, DummyTestEnv], MerSecurityPolicy
    )

    var mem = MerDummyMemory(
        control_slots=128,
        control_slot_bytes=4096,
        payload_slots=16,
        payload_slot_bytes=4096,
    )

    # 1. `DummyTestEnv.attach_request`, `push_subrequest`/`pop_subrequest`, and live
    #    `add_response_callback` / `add_finished_callback` FIFO queues.
    var env = mem.make_env()
    assert_false(env.has_request_state())

    var parent_req = make_dummy_request_from_memory(
        mem, String("GET"), String("/parent")
    )
    var prev_parent = env.attach_request(parent_req^)
    assert_false(Bool(prev_parent))
    _ = prev_parent^
    assert_true(env.has_request_state())
    assert_equal(env.mer_request().path(), "/parent")
    assert_equal(env.mer_request_state().subrequest_depth, 0)

    env.add_response_callback(_state_resp_cb_1)
    env.add_response_callback(_state_resp_cb_2)
    env.add_finished_callback(_state_fin_cb_noop)
    assert_equal(env.mer_request_state().response_callback_count(), 2)
    assert_equal(env.mer_request_state().finished_callback_count(), 1)

    # Push a nested subrequest (depth 1), register its own finished callback, then pop it.
    var sub_req = make_dummy_request_from_memory(
        mem, String("GET"), String("/sub")
    )
    env.push_subrequest(sub_req^)
    assert_equal(env.mer_request().path(), "/sub")
    assert_equal(env.mer_request_state().subrequest_depth, 1)
    env.add_finished_callback(_state_fin_cb_noop)
    assert_equal(env.mer_request_state().finished_callback_count(), 1)

    env.pop_subrequest()
    assert_true(env.has_request_state())
    assert_equal(env.mer_request().path(), "/parent")
    assert_equal(env.mer_request_state().subrequest_depth, 0)
    assert_equal(env.mer_request_state().response_callback_count(), 2)

    # Drain parent response callbacks in FIFO order.
    var drained_resp = MerResponse.text(String("ok"))
    var none_svc = NoneType()
    env.mer_request_state().drain_response_callbacks(drained_resp, none_svc)
    assert_true(
        _header_eq(
            drained_resp, "x-state-resp-order", String("/parent:cb1,cb2")
        )
    )
    assert_equal(env.mer_request_state().response_callback_count(), 0)
    _ = drained_resp^

    # Unconditionally drain parent finished callbacks and release the slot lease.
    env.finish_active_request()
    assert_false(env.has_request_state())
    _ = env^

    # 2. Direct `harness.invoke_env_handler` on an env-first `MerEnvHandler`.
    var harness = test_config(
        _AppCfg,
        control_slots=128,
        control_slot_bytes=4096,
        payload_slots=16,
        payload_slot_bytes=4096,
    )
    var env_req = harness.make_request(String("GET"), String("/"))
    var env_trace = harness.prepare_trace()
    var env_exit = harness.invoke_env_handler[_direct_env_handler](
        env_req^, Optional(env_trace.try_clone())
    )
    var env_resp = expect_exit_ok(env_exit^)
    assert_equal(_response_body_str(env_resp), "env-ok:/")
    assert_true(_header_eq(env_resp, "x-env-handler", String("live")))
    var env_entries = harness.read_trace(env_trace)
    assert_equal(len(env_entries), 1)
    assert_equal(env_entries[0], "env_handler:/")
    _ = env_resp^
    _ = env_trace^
    assert_equal(harness.check_zero_leaks(), 0)
    _ = harness^

    # 3. Effectful `DummyAclSecurityPolicy[NoneType, DummyTestEnv]` (`permits`, `remember`, `forget`).
    var root = _build_sample_resource_tree()
    var tr_intro = traverse_sync(root, String("/docs/guides/intro"))
    var acl_lineage = tr_intro.acl_lineage_child_to_root()

    var sec_req = (
        DummyRequest.from_memory(mem, String("GET"), String("/docs/guides/intro"))
        .with_principal(String("user:alice"))
        .build()
    )
    assert_true(
        _opt_str_eq(
            DummyAclSecurityPolicy[NoneType, DummyTestEnv].authenticated_userid(
                sec_req
            ),
            String("user:alice"),
        )
    )
    assert_true(
        DummyAclSecurityPolicy[NoneType, DummyTestEnv]
        .identity(sec_req)
        .is_authenticated()
    )

    var env_perm_view = mem.make_env()
    var p1 = env_perm_view.attach_request(sec_req^)
    _ = p1^
    var view_eff = DummyAclSecurityPolicy[NoneType, DummyTestEnv].permits(
        env_perm_view, acl_lineage, String("view")
    )
    var view_res = expect_exit_ok(
        run_test_effect_exit(view_eff^, env_perm_view^)
    )
    assert_true(view_res.is_allowed())

    var sec_req2 = make_dummy_request_from_memory(
        mem, String("GET"), String("/docs/guides/intro")
    )
    var env_perm_edit = mem.make_env()
    var p2 = env_perm_edit.attach_request(sec_req2^)
    _ = p2^
    var edit_eff = DummyAclSecurityPolicy[NoneType, DummyTestEnv].permits(
        env_perm_edit, acl_lineage, String("edit")
    )
    var edit_res = expect_exit_ok(
        run_test_effect_exit(edit_eff^, env_perm_edit^)
    )
    assert_true(edit_res.is_denied())

    var env_no_perm = mem.make_env()
    var no_perm_eff = DummyAclSecurityPolicy[NoneType, DummyTestEnv].permits(
        env_no_perm, acl_lineage, String(NO_PERMISSION_REQUIRED)
    )
    var no_perm_res = expect_exit_ok(
        run_test_effect_exit(no_perm_eff^, env_no_perm^)
    )
    assert_true(no_perm_res.is_allowed())

    var env_rem = mem.make_env()
    var rem_eff = DummyAclSecurityPolicy[NoneType, DummyTestEnv].remember(
        env_rem, String("alice")
    )
    var rem_hdrs = expect_exit_ok(run_test_effect_exit(rem_eff^, env_rem^))
    assert_equal(rem_hdrs.header_count(), 1)

    var env_fgt = mem.make_env()
    var fgt_eff = DummyAclSecurityPolicy[NoneType, DummyTestEnv].forget(env_fgt)
    var fgt_hdrs = expect_exit_ok(run_test_effect_exit(fgt_eff^, env_fgt^))
    assert_equal(fgt_hdrs.header_count(), 1)

    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


# ---------------------------------------------------------------------------
# Test Runner Entrypoint
# ---------------------------------------------------------------------------


def main() raises:
    test_dummy_memory_and_dummy_request_builders()
    test_dummy_resource_tree_and_traverse_sync()
    test_dummy_security_policy_modes_and_headers()
    test_harness_multi_route_tween_renderer_before_render_and_callbacks()
    test_harness_excview_recovery_and_failure_policy()
    test_dummy_test_env_has_mer_request_subrequest_callbacks_and_acl_policy()
    print("PASS: test_mer_testing_harness (6/6 suites, 0 leaked bytes)")
