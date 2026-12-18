"""Pure-Mojo unit tests for `@mpkgs/mer` Effectful Tweens (`INGRESS -> EXCVIEW -> MAIN`),
env-first lazy `MerTweenFn`, `MerTweenFactory`, `invoke_subrequest` LIFO parent restoration,
lossless live-env `EXCVIEW`, all 6 Pyramid Lifecycle Subscribers (`ApplicationCreated`..`NewResponse`),
zero-cost `comptime` subscriber skip, FIFO response callbacks, and unconditional `effect.ensuring`
finished callbacks with 0-leak regional memory verification.
"""

from std.testing import assert_equal, assert_false, assert_true
from effect import Effect, EffectConstruction
from asgi import ASGI_METHOD_GET
from effect_sql import SqlError
from mer.config import (
    MerReifiedMethodSlots,
    MerRequestMethodProvider,
    MerSyncRequestMethodProvider,
    env_effect_construction,
    env_fail,
    env_succeed,
)
from mer.configurator import Configurator
from mer.dispatch import dispatch_configured_pipeline
from mer.includes.sql import MerRetryPolicy, MerRetryTween
from mer.events import (
    AppCreatedBinding,
    ApplicationCreatedEvent,
    BeforeRenderEvent,
    BeforeTraversalBinding,
    BeforeTraversalEvent,
    ContextFoundBinding,
    ContextFoundEvent,
    EVENT_APPLICATION_CREATED,
    EVENT_BEFORE_RENDER,
    EVENT_BEFORE_TRAVERSAL,
    EVENT_CONTEXT_FOUND,
    EVENT_NEW_REQUEST,
    EVENT_NEW_RESPONSE,
    MerCallbackQueue,
    MerRenderGlobals,
    MerSubscriberRegistry,
    NewRequestBinding,
    NewRequestEvent,
    NewResponseBinding,
    NewResponseEvent,
    attach_callbacks,
    configured_subscriber_count,
    has_configured_subscribers,
    notify_before_render_if_configured,
    notify_configured_application_created,
    notify_configured_before_render,
    notify_configured_before_traversal,
    notify_configured_context_found,
    notify_configured_new_request,
    notify_configured_new_response,
)
from mer.http import HttpError, MerError, MerRequest, MerResponse
from mer.testing import (
    DummyTestEnv,
    MerDummyMemory,
    read_trace_entries,
    run_test_effect,
)
from mer.tweens import (
    EXCVIEW,
    INGRESS,
    MAIN,
    MerTweenFactory,
    TweenOrder2,
    TweenPipeline1,
    TweenPipelineWithExcview,
    assert_configured_tweens_valid,
    assert_tween_pipeline_matches_config,
    default_mer_error_recovery,
    excview_tween,
    excview_tween_sync,
    excview_tween_with_resolver,
    invoke_subrequest,
    sorted_tween_specs,
    wrap_request_lifecycle_ensuring,
)
from mer.views import BeforeRenderBinding, MerEnvHandler


# ---------------------------------------------------------------------------
# Env-First Lazy Tweens, TweenFactory, Subrequest Views & Exception Resolvers
# ---------------------------------------------------------------------------


def _outer_tween(
    mut env: DummyTestEnv, next: MerEnvHandler[NoneType, DummyTestEnv]
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.mer_request().response.set_header(
        String("X-Outer-Tween"), String("yes")
    )
    return next(env)


def _inner_tween(
    mut env: DummyTestEnv, next: MerEnvHandler[NoneType, DummyTestEnv]
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.mer_request().response.set_header(
        String("X-Inner-Tween"), String("yes")
    )
    return next(env)


def _failing_404_view(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    return env_fail[MerResponse, NoneType, DummyTestEnv](
        env,
        MerError[NoneType].http(HttpError.not_found(String("missing item"))),
    )


def _ok_view(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    var resp = MerResponse.text(String("ok-body")).merge_draft(
        env.mer_request().response
    )
    return env_succeed[MerResponse, NoneType, DummyTestEnv](env, resp^)


def _custom_notfound_recover(var err: MerError[NoneType]) -> MerResponse:
    if err.is_not_found():
        return MerResponse.text(String("custom-404"), UInt16(404))
    return default_mer_error_recovery[NoneType, DummyTestEnv](err^)


def _lazy_short_circuit_tween(
    mut env: DummyTestEnv, next: MerEnvHandler[NoneType, DummyTestEnv]
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.record_trace_static("tween:enter")
    if case .some(flag) = env.mer_request().header("x-short-circuit"):
        if flag == "1":
            var blocked = MerResponse.text(
                String("rate-limited"), UInt16(429)
            ).set_header(String("Retry-After"), String("30"))
            return env_succeed[MerResponse, NoneType, DummyTestEnv](
                env, blocked^
            )
    return next(env)


def _traced_inner_view(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.record_trace_static("view:ran")
    return env_succeed[MerResponse, NoneType, DummyTestEnv](
        env, MerResponse.text(String("inner-ok"))
    )


struct _PrefixTweenFactory(
    Copyable, ImplicitlyCopyable, MerTweenFactory, Movable
):
    comptime Err = NoneType
    comptime Env = DummyTestEnv
    comptime State = String

    def __init__(out self):
        pass

    @staticmethod
    def init_state(services: NoneType) raises MerError[NoneType] -> String:
        _ = services
        return String("factory-v1")

    @staticmethod
    def handle(
        mut env: DummyTestEnv,
        state: String,
        next: MerEnvHandler[NoneType, DummyTestEnv],
    ) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
        env.mer_request().response.set_header(
            String("X-Tween-Factory"), state.copy()
        )
        return next(env)


def _sub_finished_cb(mut req: MerRequest):
    req.locale_name = String("sub-finished")


def _sub_ok_handler(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    var depth = env.mer_request_state().subrequest_depth
    env.record_trace(
        String("sub:ok:")
        + env.mer_request().path()
        + String(":depth=")
        + String(depth)
    )
    env.add_finished_callback(_sub_finished_cb)
    return env_succeed[MerResponse, NoneType, DummyTestEnv](
        env, MerResponse.text(String("from-sub"))
    )


def _after_sub_ok_check_parent(
    var cap: NoneType, var sub_resp: MerResponse, mut env: DummyTestEnv
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    _ = cap
    var p_path = env.mer_request().path()
    var p_depth = env.mer_request_state().subrequest_depth
    var p_hdr = String("")
    if case .some(val) = env.mer_request().header("x-parent"):
        p_hdr = val.copy()
    env.record_trace(
        String("parent:after:") + p_path + String(":depth=") + String(p_depth)
    )
    var resp = MerResponse.text(
        p_path + String("|") + sub_resp.body_text
    ).set_header(String("X-Parent-Restored"), p_hdr)
    return env_succeed[MerResponse, NoneType, DummyTestEnv](env, resp^)


def _parent_ok_subrequest_view(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.record_trace(String("parent:before:") + env.mer_request().path())
    var sub_req: MerRequest
    var c: EffectConstruction[MerError[NoneType], DummyTestEnv]
    try:
        sub_req = MerRequest.dummy(
            String("GET"),
            String("/sub-ok"),
            env.control_memory(),
            env.asgi_payload_allocator(),
        )
        c = env_effect_construction[NoneType, DummyTestEnv](env)
    except mem_err:
        return env_fail[MerResponse, NoneType, DummyTestEnv](
            env, MerError[NoneType].from_memory(mem_err)
        )
    var sub_eff = invoke_subrequest[NoneType, DummyTestEnv, _sub_ok_handler](
        env, sub_req^
    )
    return sub_eff^.flat_map_once_with_storage[
        NoneType, MerResponse, _after_sub_ok_check_parent
    ](c, NoneType())


def _sub_fail_handler(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    var depth = env.mer_request_state().subrequest_depth
    env.record_trace(
        String("sub:fail:")
        + env.mer_request().path()
        + String(":depth=")
        + String(depth)
    )
    env.add_finished_callback(_sub_finished_cb)
    return env_fail[MerResponse, NoneType, DummyTestEnv](
        env, MerError[NoneType].http(HttpError.not_found(String("sub missing")))
    )


def _after_sub_err_check_parent(
    cap: NoneType, var err: MerError[NoneType], mut env: DummyTestEnv
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    _ = cap
    var status_code = err.to_http_error().status_code
    _ = err^
    var p_path = env.mer_request().path()
    var p_depth = env.mer_request_state().subrequest_depth
    var p_hdr = String("")
    if case .some(val) = env.mer_request().header("x-parent"):
        p_hdr = val.copy()
    env.record_trace(
        String("parent:recovered:")
        + p_path
        + String(":depth=")
        + String(p_depth)
    )
    var resp = MerResponse.text(
        p_path + String("|err=") + String(status_code)
    ).set_header(String("X-Parent-Restored"), p_hdr)
    return env_succeed[MerResponse, NoneType, DummyTestEnv](env, resp^)


def _parent_err_subrequest_view(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.record_trace(String("parent:before:") + env.mer_request().path())
    var sub_req: MerRequest
    var c: EffectConstruction[MerError[NoneType], DummyTestEnv]
    try:
        sub_req = MerRequest.dummy(
            String("GET"),
            String("/sub-err"),
            env.control_memory(),
            env.asgi_payload_allocator(),
        )
        c = env_effect_construction[NoneType, DummyTestEnv](env)
    except mem_err:
        return env_fail[MerResponse, NoneType, DummyTestEnv](
            env, MerError[NoneType].from_memory(mem_err)
        )
    var sub_eff = invoke_subrequest[NoneType, DummyTestEnv, _sub_fail_handler](
        env, sub_req^
    )
    return sub_eff^.catch_all_with_storage[
        NoneType, _after_sub_err_check_parent
    ](c, NoneType())


def _failing_403_with_stale_draft_view(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.mer_request().response.set_header(
        String("X-View-Draft"), String("dirty")
    )
    return env_fail[MerResponse, NoneType, DummyTestEnv](
        env, MerError[NoneType].http(HttpError.forbidden(String("denied")))
    )


def _lossless_exc_resolver(
    mut env: DummyTestEnv, var err: MerError[NoneType]
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    var status_code = err.to_http_error().status_code
    _ = err^
    ref live_req = env.mer_request()
    var draft_cleared = String("true") if live_req.response.is_empty() else String(
        "false"
    )
    var client_hdr = String("")
    if case .some(h) = live_req.header("x-client-header"):
        client_hdr = h.copy()
    var cookie_hdr = String("")
    if case .some(ck) = live_req.header("cookie"):
        cookie_hdr = ck.copy()
    var live_nonce = String("")
    if case .some(n) = live_req.nonce():
        live_nonce = n.copy()
    var match_id = String("")
    if case .some(mid) = live_req.matchdict("id"):
        match_id = mid.copy()
    var resp = (
        MerResponse.text(String("lossless-403"), status_code)
        .set_header(String("X-Draft-Cleared"), draft_cleared)
        .set_header(String("X-Live-Header"), client_hdr)
        .set_header(String("X-Live-Cookie"), cookie_hdr)
        .set_header(String("X-Live-Nonce"), live_nonce)
        .set_header(String("X-Live-Match"), match_id)
        .set_header(String("X-Live-Locale"), live_req.locale_name.copy())
    )
    return env_succeed[MerResponse, NoneType, DummyTestEnv](env, resp^)


# ---------------------------------------------------------------------------
# All 6 Pyramid Lifecycle Subscribers & Request Callbacks
# ---------------------------------------------------------------------------


def _sub_app_created(ev: ApplicationCreatedEvent):
    _ = ev.route_count


def _sub_new_request(mut ev: NewRequestEvent, mut req: MerRequest):
    _ = ev.path
    req.response.set_header(String("X-Event-NewRequest"), String("fired"))


def _sub_before_traversal(mut ev: BeforeTraversalEvent, mut req: MerRequest):
    _ = ev.route_name
    req.response.set_header(String("X-Event-BeforeTraversal"), String("fired"))


def _sub_context_found(mut ev: ContextFoundEvent, mut req: MerRequest):
    _ = ev.context_kind
    req.response.set_header(String("X-Event-ContextFound"), String("fired"))


def _sub_before_render(mut ev: BeforeRenderEvent):
    ev.set(String("app_title"), String("Mer Demo"))


def _sub_new_response(ev: NewResponseEvent, mut resp: MerResponse):
    _ = ev
    resp = resp^.set_header(String("X-Event-NewResponse"), String("fired"))


def _resp_cb_1(mut resp: MerResponse, mut env: DummyTestEnv):
    resp = resp^.set_header(String("X-Callback-1"), String("first"))
    env.record_trace_static("resp_cb_1")


def _resp_cb_2(mut resp: MerResponse, mut env: DummyTestEnv):
    resp = resp^.set_header(String("X-Callback-2"), String("second"))
    env.record_trace_static("resp_cb_2")


def _fin_cb_1(mut env: DummyTestEnv):
    env.record_trace_static("fin_cb_1")


def _fin_cb_2(mut env: DummyTestEnv):
    env.record_trace_static("fin_cb_2")


# ---------------------------------------------------------------------------
# 1. Tween Pipeline (`INGRESS -> Outer -> EXCVIEW -> Inner -> MAIN`) & Recovery
# ---------------------------------------------------------------------------


def test_tween_pipeline_and_excview_recovery() raises:
    comptime CFG = (
        Configurator()
        .add_tween["outer", _outer_tween, under=INGRESS, over=EXCVIEW]()
        .add_tween["inner", _inner_tween, under=EXCVIEW, over=MAIN]()
        .commit()
    )
    assert_configured_tweens_valid[type_of(CFG), NoneType, DummyTestEnv]()
    assert_tween_pipeline_matches_config[
        type_of(CFG), TweenOrder2["outer", "inner"]
    ]()
    var specs = sorted_tween_specs[type_of(CFG)]()
    assert_equal(len(specs), 2)
    assert_equal(specs[0].name, "outer")
    assert_equal(specs[1].name, "inner")

    var mem = MerDummyMemory(
        control_slots=64,
        control_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
    )

    # 1. Pipeline with EXCVIEW recovers expected 404 MerError cleanly!
    comptime Pipe = TweenPipelineWithExcview[
        NoneType,
        DummyTestEnv,
        _outer_tween,
        excview_tween[NoneType, DummyTestEnv],
        _inner_tween,
        _failing_404_view,
    ]
    var req1 = MerRequest.dummy(
        String("GET"),
        String("/missing"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env1 = mem.make_env()
    _ = env1.attach_request(req1^)
    var c1 = env_effect_construction[NoneType, DummyTestEnv](env1)
    var eff1 = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](c1, Pipe.call(env1))
    var out1 = run_test_effect(eff1^, env1^)
    assert_true(out1.is_success())
    var resp1_opt: Optional[MerResponse]
    try:
        resp1_opt = out1^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp1 = resp1_opt.take()
    assert_equal(resp1.status_code, UInt16(404))
    _ = resp1^

    # 2. Custom sync excview recovery returns custom 404 body!
    var req2 = MerRequest.dummy(
        String("GET"),
        String("/missing"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env2 = mem.make_env()
    _ = env2.attach_request(req2^)
    var c2 = env_effect_construction[NoneType, DummyTestEnv](env2)
    var eff2 = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](
        c2,
        excview_tween_sync[
            NoneType, DummyTestEnv, _custom_notfound_recover, _failing_404_view
        ](env2),
    )
    var out2 = run_test_effect(eff2^, env2^)
    assert_true(out2.is_success())
    var resp2_opt: Optional[MerResponse]
    try:
        resp2_opt = out2^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp2 = resp2_opt.take()
    assert_equal(resp2.status_code, UInt16(404))
    assert_equal(resp2.body_text, "custom-404")
    _ = resp2^

    # 3. Success path passes through outer -> excview -> inner -> ok_view
    comptime OkPipe = TweenPipelineWithExcview[
        NoneType,
        DummyTestEnv,
        _outer_tween,
        excview_tween[NoneType, DummyTestEnv],
        _inner_tween,
        _ok_view,
    ]
    var req3 = MerRequest.dummy(
        String("GET"),
        String("/ok"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env3 = mem.make_env()
    _ = env3.attach_request(req3^)
    var c3 = env_effect_construction[NoneType, DummyTestEnv](env3)
    var eff3 = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](c3, OkPipe.call(env3))
    var out3 = run_test_effect(eff3^, env3^)
    assert_true(out3.is_success())
    var resp3_opt: Optional[MerResponse]
    try:
        resp3_opt = out3^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp3 = resp3_opt.take()
    assert_equal(resp3.status_code, UInt16(200))
    if case .some(o_hdr) = resp3.header(StaticString("X-Outer-Tween")):
        assert_equal(o_hdr, "yes")
    else:
        assert_true(False)
    if case .some(i_hdr) = resp3.header(StaticString("X-Inner-Tween")):
        assert_equal(i_hdr, "yes")
    else:
        assert_true(False)
    _ = resp3^

    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


# ---------------------------------------------------------------------------
# 2. Lazy Env-First `MerTweenFn` Skipping `next` & `MerTweenFactory`
# ---------------------------------------------------------------------------


def test_lazy_env_first_tween_and_tween_factory() raises:
    var mem = MerDummyMemory(
        control_slots=64,
        control_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
    )
    comptime LazyPipe = TweenPipeline1[
        NoneType, DummyTestEnv, _lazy_short_circuit_tween, _traced_inner_view
    ]

    # 1a. Short-circuit path: tween returns 429 WITHOUT calling `next(env)`!
    var trace1 = mem.prepare_trace()
    var req1 = MerRequest.dummy(
        String("GET"),
        String("/guarded"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req1.set_dummy_header(String("X-Short-Circuit"), String("1"))
    var env1 = mem.make_env(Optional(trace1.try_clone()))
    _ = env1.attach_request(req1^)
    var c1 = env_effect_construction[NoneType, DummyTestEnv](env1)
    var eff1 = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](c1, LazyPipe.call(env1))
    var out1 = run_test_effect(eff1^, env1^)
    assert_true(out1.is_success())
    var resp1_opt: Optional[MerResponse]
    try:
        resp1_opt = out1^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp1 = resp1_opt.take()
    assert_equal(resp1.status_code, UInt16(429))
    assert_equal(resp1.body_text, "rate-limited")
    if case .some(ra) = resp1.header("retry-after"):
        assert_equal(ra, "30")
    else:
        assert_true(False)
    var entries1 = read_trace_entries(trace1)
    assert_equal(len(entries1), 1)
    assert_equal(entries1[0], "tween:enter")
    _ = resp1^
    _ = trace1^

    # 1b. Pass-through path: tween invokes `next(env)` -> inner view runs
    var trace2 = mem.prepare_trace()
    var req2 = MerRequest.dummy(
        String("GET"),
        String("/guarded"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env2 = mem.make_env(Optional(trace2.try_clone()))
    _ = env2.attach_request(req2^)
    var c2 = env_effect_construction[NoneType, DummyTestEnv](env2)
    var eff2 = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](c2, LazyPipe.call(env2))
    var out2 = run_test_effect(eff2^, env2^)
    assert_true(out2.is_success())
    var resp2_opt: Optional[MerResponse]
    try:
        resp2_opt = out2^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp2 = resp2_opt.take()
    assert_equal(resp2.status_code, UInt16(200))
    assert_equal(resp2.body_text, "inner-ok")
    var entries2 = read_trace_entries(trace2)
    assert_equal(len(entries2), 2)
    assert_equal(entries2[0], "tween:enter")
    assert_equal(entries2[1], "view:ran")
    _ = resp2^
    _ = trace2^

    # 2. `MerTweenFactory` registered on `Configurator` and executed via `dispatch_configured_pipeline`
    comptime FactoryCfg = (
        Configurator()
        .add_tween[
            "prefix_factory",
            _PrefixTweenFactory,
            under=INGRESS,
            over=EXCVIEW,
        ]()
        .add_route["ping", "/ping", ASGI_METHOD_GET]()
        .add_view[_traced_inner_view, route="ping"]()
        .commit()
    )
    assert_configured_tweens_valid[
        type_of(FactoryCfg), NoneType, DummyTestEnv
    ]()
    var req3 = MerRequest.dummy(
        String("GET"),
        String("/ping"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env3 = mem.make_env(max_render_bytes=4096, max_problem_bytes=4096)
    _ = env3.attach_request(req3^)
    var c3 = env_effect_construction[NoneType, DummyTestEnv](env3)
    var eff3 = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](
        c3,
        dispatch_configured_pipeline[
            type_of(FactoryCfg), NoneType, DummyTestEnv, 4096, 4096
        ](env3),
    )
    var out3 = run_test_effect(eff3^, env3^)
    assert_true(out3.is_success())
    var resp3_opt: Optional[MerResponse]
    try:
        resp3_opt = out3^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp3 = resp3_opt.take()
    assert_equal(resp3.status_code, UInt16(200))
    assert_equal(resp3.body_text, "inner-ok")
    if case .some(tf) = resp3.header("x-tween-factory"):
        assert_equal(tf, "factory-v1")
    else:
        assert_true(False)
    _ = resp3^

    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


# ---------------------------------------------------------------------------
# 3. `invoke_subrequest` LIFO Parent Restoration (Success & Error Paths)
# ---------------------------------------------------------------------------


def test_invoke_subrequest_lifo_parent_restoration() raises:
    var mem = MerDummyMemory(
        control_slots=64,
        control_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
    )

    # 1. Subrequest success path restores parent request LIFO with depth back to 0
    var trace_ok = mem.prepare_trace()
    var parent_req1 = MerRequest.dummy(
        String("GET"),
        String("/parent"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    parent_req1.set_dummy_header(String("X-Parent"), String("keep"))
    var env1 = mem.make_env(Optional(trace_ok.try_clone()))
    _ = env1.attach_request(parent_req1^)
    var c1 = env_effect_construction[NoneType, DummyTestEnv](env1)
    var eff1 = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](c1, _parent_ok_subrequest_view(env1))
    var out1 = run_test_effect(eff1^, env1^)
    assert_true(out1.is_success())
    var resp1_opt: Optional[MerResponse]
    try:
        resp1_opt = out1^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp1 = resp1_opt.take()
    assert_equal(resp1.body_text, "/parent|from-sub")
    if case .some(ph) = resp1.header("x-parent-restored"):
        assert_equal(ph, "keep")
    else:
        assert_true(False)
    var entries_ok = read_trace_entries(trace_ok)
    assert_equal(len(entries_ok), 3)
    assert_equal(entries_ok[0], "parent:before:/parent")
    assert_equal(entries_ok[1], "sub:ok:/sub-ok:depth=1")
    assert_equal(entries_ok[2], "parent:after:/parent:depth=0")
    _ = resp1^
    _ = trace_ok^

    # 2. Subrequest error path still drains subrequest & restores parent request LIFO
    var trace_err = mem.prepare_trace()
    var parent_req2 = MerRequest.dummy(
        String("GET"),
        String("/parent"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    parent_req2.set_dummy_header(String("X-Parent"), String("keep"))
    var env2 = mem.make_env(Optional(trace_err.try_clone()))
    _ = env2.attach_request(parent_req2^)
    var c2 = env_effect_construction[NoneType, DummyTestEnv](env2)
    var eff2 = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](c2, _parent_err_subrequest_view(env2))
    var out2 = run_test_effect(eff2^, env2^)
    assert_true(out2.is_success())
    var resp2_opt: Optional[MerResponse]
    try:
        resp2_opt = out2^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp2 = resp2_opt.take()
    assert_equal(resp2.body_text, "/parent|err=404")
    if case .some(ph2) = resp2.header("x-parent-restored"):
        assert_equal(ph2, "keep")
    else:
        assert_true(False)
    var entries_err = read_trace_entries(trace_err)
    assert_equal(len(entries_err), 3)
    assert_equal(entries_err[0], "parent:before:/parent")
    assert_equal(entries_err[1], "sub:fail:/sub-err:depth=1")
    assert_equal(entries_err[2], "parent:recovered:/parent:depth=0")
    _ = resp2^
    _ = trace_err^

    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


# ---------------------------------------------------------------------------
# 4. Lossless Live-Env `EXCVIEW` (Preserves Request, Resets Only Draft)
# ---------------------------------------------------------------------------


def test_lossless_live_env_excview() raises:
    var mem = MerDummyMemory(
        control_slots=64,
        control_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
    )
    var req = MerRequest.dummy(
        String("GET"),
        String("/secret/42"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req.set_dummy_header(String("X-Client-Header"), String("live-value"))
    req.set_dummy_header(String("Cookie"), String("sid=s1"))
    req.set_dummy_nonce(String("nonce-live-99"))
    req.set_matchdict_entry(String("id"), String("42"))
    req.locale_name = String("fr-CA")
    req.response.set_header(String("X-Stale-Draft"), String("must-clear"))
    req.response.set_status(UInt16(201))

    var env = mem.make_env()
    _ = env.attach_request(req^)
    var c = env_effect_construction[NoneType, DummyTestEnv](env)
    var eff = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](
        c,
        excview_tween_with_resolver[
            NoneType, DummyTestEnv, _lossless_exc_resolver
        ](env, _failing_403_with_stale_draft_view),
    )
    var out = run_test_effect(eff^, env^)
    assert_true(out.is_success())
    var resp_opt: Optional[MerResponse]
    try:
        resp_opt = out^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp = resp_opt.take()
    assert_equal(resp.status_code, UInt16(403))
    assert_equal(resp.body_text, "lossless-403")
    assert_false(resp.has_header("x-stale-draft"))
    assert_false(resp.has_header("x-view-draft"))
    if case .some(dc) = resp.header("x-draft-cleared"):
        assert_equal(dc, "true")
    else:
        assert_true(False)
    if case .some(lh) = resp.header("x-live-header"):
        assert_equal(lh, "live-value")
    else:
        assert_true(False)
    if case .some(lc) = resp.header("x-live-cookie"):
        assert_equal(lc, "sid=s1")
    else:
        assert_true(False)
    if case .some(ln) = resp.header("x-live-nonce"):
        assert_equal(ln, "nonce-live-99")
    else:
        assert_true(False)
    if case .some(lm) = resp.header("x-live-match"):
        assert_equal(lm, "42")
    else:
        assert_true(False)
    if case .some(ll) = resp.header("x-live-locale"):
        assert_equal(ll, "fr-CA")
    else:
        assert_true(False)
    _ = resp^

    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


# ---------------------------------------------------------------------------
# 5. All 6 Pyramid Lifecycle Subscribers, Comptime Skip & Request Callbacks
# ---------------------------------------------------------------------------


def test_lifecycle_events_comptime_skip_and_callbacks() raises:
    comptime EmptySubCfg = Configurator().add_route["home", "/"]().commit()
    comptime AllSubFnCfg = (
        Configurator()
        .add_route["home", "/"]()
        .add_subscriber[EVENT_APPLICATION_CREATED, _sub_app_created]()
        .add_subscriber[EVENT_NEW_REQUEST, _sub_new_request]()
        .add_subscriber[EVENT_BEFORE_TRAVERSAL, _sub_before_traversal]()
        .add_subscriber[EVENT_CONTEXT_FOUND, _sub_context_found]()
        .add_subscriber[EVENT_BEFORE_RENDER, _sub_before_render]()
        .add_subscriber[EVENT_NEW_RESPONSE, _sub_new_response]()
        .commit()
    )
    comptime AllSubBindingCfg = (
        Configurator()
        .add_route["home", "/"]()
        .add_subscriber[
            EVENT_APPLICATION_CREATED, AppCreatedBinding[_sub_app_created]
        ]()
        .add_subscriber[
            EVENT_NEW_REQUEST, NewRequestBinding[_sub_new_request]
        ]()
        .add_subscriber[
            EVENT_BEFORE_TRAVERSAL,
            BeforeTraversalBinding[_sub_before_traversal],
        ]()
        .add_subscriber[
            EVENT_CONTEXT_FOUND, ContextFoundBinding[_sub_context_found]
        ]()
        .add_subscriber[
            EVENT_BEFORE_RENDER, BeforeRenderBinding[_sub_before_render]
        ]()
        .add_subscriber[
            EVENT_NEW_RESPONSE, NewResponseBinding[_sub_new_response]
        ]()
        .commit()
    )

    comptime assert not has_configured_subscribers[
        type_of(EmptySubCfg), EVENT_BEFORE_RENDER
    ]()
    comptime assert has_configured_subscribers[
        type_of(AllSubFnCfg), EVENT_APPLICATION_CREATED
    ]()
    comptime assert has_configured_subscribers[
        type_of(AllSubFnCfg), EVENT_NEW_REQUEST
    ]()
    comptime assert has_configured_subscribers[
        type_of(AllSubFnCfg), EVENT_BEFORE_TRAVERSAL
    ]()
    comptime assert has_configured_subscribers[
        type_of(AllSubFnCfg), EVENT_CONTEXT_FOUND
    ]()
    comptime assert has_configured_subscribers[
        type_of(AllSubFnCfg), EVENT_BEFORE_RENDER
    ]()
    comptime assert has_configured_subscribers[
        type_of(AllSubFnCfg), EVENT_NEW_RESPONSE
    ]()
    assert_equal(
        configured_subscriber_count[
            type_of(AllSubBindingCfg), EVENT_APPLICATION_CREATED
        ](),
        1,
    )
    assert_equal(
        configured_subscriber_count[
            type_of(AllSubBindingCfg), EVENT_NEW_REQUEST
        ](),
        1,
    )
    assert_equal(
        configured_subscriber_count[
            type_of(AllSubBindingCfg), EVENT_BEFORE_TRAVERSAL
        ](),
        1,
    )
    assert_equal(
        configured_subscriber_count[
            type_of(AllSubBindingCfg), EVENT_CONTEXT_FOUND
        ](),
        1,
    )
    assert_equal(
        configured_subscriber_count[
            type_of(AllSubBindingCfg), EVENT_BEFORE_RENDER
        ](),
        1,
    )
    assert_equal(
        configured_subscriber_count[
            type_of(AllSubBindingCfg), EVENT_NEW_RESPONSE
        ](),
        1,
    )

    # Zero-cost comptime skip over unparameterized `MerSubscriberRegistry`:
    var reg = MerSubscriberRegistry()
    reg.add_before_render(_sub_before_render)
    reg.add_new_response(_sub_new_response)
    var br_ev = BeforeRenderEvent(
        String("html"),
        String(""),
        String("root"),
        String("home"),
        MerRenderGlobals(),
    )
    notify_before_render_if_configured[type_of(EmptySubCfg)](reg, br_ev)
    assert_false(br_ev.contains(String("app_title")))
    notify_before_render_if_configured[type_of(AllSubFnCfg)](reg, br_ev)
    assert_true(br_ev.contains(String("app_title")))
    if case .some(title) = br_ev.get(String("app_title")):
        assert_equal(title, "Mer Demo")
    else:
        assert_true(False)

    var mem = MerDummyMemory(
        control_slots=64,
        control_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
    )

    # Direct dispatch across all 6 configured Pyramid lifecycle bindings:
    var app_ev = ApplicationCreatedEvent.from_config[type_of(AllSubBindingCfg)]()
    notify_configured_application_created[type_of(AllSubBindingCfg)](app_ev)

    var sub_req = MerRequest.dummy(
        String("GET"),
        String("/"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var nr_ev = NewRequestEvent.from_request(sub_req)
    notify_configured_new_request[type_of(AllSubBindingCfg)](nr_ev, sub_req)
    var bt_ev = BeforeTraversalEvent.from_request(sub_req)
    notify_configured_before_traversal[type_of(AllSubBindingCfg)](
        bt_ev, sub_req
    )
    var cf_ev = ContextFoundEvent.from_request(sub_req, String("Root"))
    notify_configured_context_found[type_of(AllSubBindingCfg)](cf_ev, sub_req)
    if case .some(h1) = sub_req.response.header("x-event-newrequest"):
        assert_equal(h1, "fired")
    else:
        assert_true(False)
    if case .some(h2) = sub_req.response.header("x-event-beforetraversal"):
        assert_equal(h2, "fired")
    else:
        assert_true(False)
    if case .some(h3) = sub_req.response.header("x-event-contextfound"):
        assert_equal(h3, "fired")
    else:
        assert_true(False)

    var br_ev2 = BeforeRenderEvent(
        String("html"),
        String(""),
        String("Root"),
        String("home"),
        MerRenderGlobals(),
    )
    notify_configured_before_render[type_of(AllSubBindingCfg)](br_ev2)
    if case .some(t2) = br_ev2.get(String("app_title")):
        assert_equal(t2, "Mer Demo")
    else:
        assert_true(False)

    var sub_resp = MerResponse.text(String("ok"))
    var resp_ev = NewResponseEvent.from_response(sub_resp, String("home"))
    notify_configured_new_response[type_of(AllSubBindingCfg)](resp_ev, sub_resp)
    if case .some(h4) = sub_resp.header("x-event-newresponse"):
        assert_equal(h4, "fired")
    else:
        assert_true(False)
    _ = sub_resp^
    _ = sub_req^

    # Success path: response_callbacks run FIFO, THEN finished_callbacks run FIFO via `ensuring`
    var trace_ok = mem.prepare_trace()
    var req_ok = MerRequest.dummy(
        String("GET"),
        String("/"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env_ok = mem.make_env(Optional(trace_ok.try_clone()))
    _ = env_ok.attach_request(req_ok^)
    var cbs_ok = MerCallbackQueue[DummyTestEnv]()
    cbs_ok.add_response_callback(_resp_cb_1)
    cbs_ok.add_response_callback(_resp_cb_2)
    cbs_ok.add_finished_callback(_fin_cb_1)
    cbs_ok.add_finished_callback(_fin_cb_2)
    var c_ok = env_effect_construction[NoneType, DummyTestEnv](env_ok)
    var eff_ok = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](
        c_ok,
        attach_callbacks[NoneType, DummyTestEnv](
            _ok_view(env_ok), cbs_ok^, mem.clone_control()
        ),
    )
    var out_ok = run_test_effect(eff_ok^, env_ok^)
    assert_true(out_ok.is_success())
    var resp_ok_opt: Optional[MerResponse]
    try:
        resp_ok_opt = out_ok^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp_ok = resp_ok_opt.take()
    if case .some(cb1) = resp_ok.header(StaticString("X-Callback-1")):
        assert_equal(cb1, "first")
    else:
        assert_true(False)
    if case .some(cb2) = resp_ok.header(StaticString("X-Callback-2")):
        assert_equal(cb2, "second")
    else:
        assert_true(False)
    var entries_ok = read_trace_entries(trace_ok)
    assert_equal(len(entries_ok), 4)
    assert_equal(entries_ok[0], "resp_cb_1")
    assert_equal(entries_ok[1], "resp_cb_2")
    assert_equal(entries_ok[2], "fin_cb_1")
    assert_equal(entries_ok[3], "fin_cb_2")
    _ = resp_ok^
    _ = trace_ok^

    # Failure path: response_callbacks MUST NOT run, finished_callbacks MUST run via `ensuring`!
    var trace_err = mem.prepare_trace()
    var req_err = MerRequest.dummy(
        String("GET"),
        String("/fail"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env_err = mem.make_env(Optional(trace_err.try_clone()))
    _ = env_err.attach_request(req_err^)
    var cbs_err = MerCallbackQueue[DummyTestEnv]()
    cbs_err.add_response_callback(_resp_cb_1)
    cbs_err.add_finished_callback(_fin_cb_1)
    cbs_err.add_finished_callback(_fin_cb_2)
    var c_err = env_effect_construction[NoneType, DummyTestEnv](env_err)
    var eff_err = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](
        c_err,
        attach_callbacks[NoneType, DummyTestEnv](
            _failing_404_view(env_err), cbs_err^, mem.clone_control()
        ),
    )
    var out_err = run_test_effect(eff_err^, env_err^)
    assert_false(out_err.is_success())
    _ = out_err^
    var entries_err = read_trace_entries(trace_err)
    assert_equal(len(entries_err), 2)
    assert_equal(entries_err[0], "fin_cb_1")
    assert_equal(entries_err[1], "fin_cb_2")
    _ = trace_err^

    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


# ---------------------------------------------------------------------------
# 6. Pillar 3: `add_request_method` (`MerReifiedMethodSlots`), `MerRetryTween`
#    (Retries Transient Conflicts, NEVER Retries `CommitOutcomeUnknown`), &
#    `set_explicit_tweens`
# ---------------------------------------------------------------------------


struct _TenantMethodProvider(MerSyncRequestMethodProvider):
    comptime Value = String
    comptime REIFY = True
    comptime Env = DummyTestEnv

    @staticmethod
    def compute(mut env: DummyTestEnv) -> String:
        if env.has_request_state():
            if case .some(t) = env.mer_request().header("x-tenant"):
                return t.copy()
        return String("default-tenant")


struct _TestConflictRetryPolicy(MerRetryPolicy):
    comptime Err = NoneType
    comptime ATTEMPTS = 3

    @staticmethod
    def is_retryable(err: MerError[Self.Err]) -> Bool:
        return err.is_sql_retryable_conflict()


def _flaky_conflict_view(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    var prior = len(env.trace_entries())
    env.record_trace_static("attempt")
    if prior == 0:
        env.mer_request().response.set_header(
            String("X-Stale-Attempt"), String("dirty")
        )
        return env_fail[MerResponse, NoneType, DummyTestEnv](
            env,
            MerError[NoneType].from_sql(SqlError.from_status(SqlError.Provider)),
        )
    if prior == 1:
        return env_fail[MerResponse, NoneType, DummyTestEnv](
            env,
            MerError[NoneType].from_sql(
                SqlError.from_status(SqlError.MemoryBusy)
            ),
        )
    var resp = MerResponse.text(String("retry-succeeded")).merge_draft(
        env.mer_request().response
    )
    return env_succeed[MerResponse, NoneType, DummyTestEnv](env, resp^)


def _commit_unknown_view(
    mut env: DummyTestEnv,
) -> Effect[MerResponse, MerError[NoneType], DummyTestEnv]:
    env.record_trace_static("uncertain")
    return env_fail[MerResponse, NoneType, DummyTestEnv](
        env,
        MerError[NoneType].from_sql(
            SqlError.from_status(SqlError.CommitOutcomeUnknown)
        ),
    )


def test_request_methods_reified_slots_and_mer_retry_tween() raises:
    comptime assert conforms_to(_TenantMethodProvider, MerRequestMethodProvider)
    comptime assert conforms_to(
        _TenantMethodProvider, MerSyncRequestMethodProvider
    )

    comptime MethodCfg = (
        Configurator()
        .add_request_method["tenant", _TenantMethodProvider, reify=True]()
        .add_tween["outer", _outer_tween, under=INGRESS, over=EXCVIEW]()
        .add_tween["inner", _inner_tween, under=EXCVIEW, over=MAIN]()
        .set_explicit_tweens["outer, EXCVIEW, inner, MAIN"]()
        .add_route["home", "/", ASGI_METHOD_GET]()
        .commit()
    )
    comptime Intro = type_of(MethodCfg).Introspector
    assert_equal(Intro.request_method_count(), 1)
    assert_true(Intro.uses_explicit_tweens())
    var eff_tweens = Intro.effective_tween_names()
    assert_equal(len(eff_tweens), 3)
    assert_equal(eff_tweens[0], "outer")
    assert_equal(eff_tweens[1], String(EXCVIEW))
    assert_equal(eff_tweens[2], "inner")

    var mem = MerDummyMemory(
        control_slots=64,
        control_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
    )

    # 1. `MerReifiedMethodSlots`: regional store / get / replace / clear with 0 leaks.
    var req_m = MerRequest.dummy(
        String("GET"),
        String("/"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req_m.set_dummy_header(String("X-Tenant"), String("acme"))
    var env_m = mem.make_env()
    _ = env_m.attach_request(req_m^)
    var computed = _TenantMethodProvider.compute(env_m)
    assert_equal(computed, "acme")

    ref slots = env_m.mer_request_state().reified_slots
    assert_equal(slots.count(), 0)
    assert_false(slots.has(StaticString("tenant")))
    slots.store[String](
        StaticString("tenant"), computed^, mem.payload_allocator()
    )
    assert_equal(slots.count(), 1)
    assert_true(slots.has(StaticString("tenant")))
    if case .some(ptr) = slots.get[String](StaticString("tenant")):
        assert_equal(ptr[], "acme")
    else:
        assert_true(False)
    # Overwriting existing reified slot destroys prior value cleanly without growing count.
    slots.store[String](
        StaticString("tenant"),
        String("globex"),
        mem.payload_allocator(),
    )
    assert_equal(slots.count(), 1)
    if case .some(ptr2) = slots.get[String](StaticString("tenant")):
        assert_equal(ptr2[], "globex")
    else:
        assert_true(False)
    slots.clear()
    assert_equal(slots.count(), 0)
    env_m.finish_active_request()
    _ = env_m^

    # 2. `MerRetryTween`: retries transient conflicts up to ATTEMPTS=3 & clears stale draft.
    comptime RetryTween = MerRetryTween[_TestConflictRetryPolicy, DummyTestEnv]
    var trace_ok = mem.prepare_trace()
    var req_ok = MerRequest.dummy(
        String("POST"),
        String("/orders"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env_ok = mem.make_env(Optional(trace_ok.try_clone()))
    _ = env_ok.attach_request(req_ok^)
    var c_ok = env_effect_construction[NoneType, DummyTestEnv](env_ok)
    var eff_ok = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](c_ok, RetryTween.apply(env_ok, _flaky_conflict_view))
    var out_ok = run_test_effect(eff_ok^, env_ok^)
    assert_true(out_ok.is_success())
    var resp_ok_opt: Optional[MerResponse]
    try:
        resp_ok_opt = out_ok^.take()
    except mer_err:
        raise Error(String(mer_err))
    var resp_ok = resp_ok_opt.take()
    assert_equal(resp_ok.status_code, UInt16(200))
    assert_equal(resp_ok.body_text, "retry-succeeded")
    assert_false(resp_ok.has_header("x-stale-attempt"))
    var ok_entries = read_trace_entries(trace_ok)
    assert_equal(len(ok_entries), 3)
    _ = resp_ok^
    _ = trace_ok^

    # 3. `MerRetryTween`: HARD INVARIANT — NEVER retries `CommitOutcomeUnknown`!
    var trace_unk = mem.prepare_trace()
    var req_unk = MerRequest.dummy(
        String("POST"),
        String("/orders"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    var env_unk = mem.make_env(Optional(trace_unk.try_clone()))
    _ = env_unk.attach_request(req_unk^)
    var c_unk = env_effect_construction[NoneType, DummyTestEnv](env_unk)
    var eff_unk = wrap_request_lifecycle_ensuring[
        MerResponse, NoneType, DummyTestEnv
    ](c_unk, RetryTween.apply(env_unk, _commit_unknown_view))
    var out_unk = run_test_effect(eff_unk^, env_unk^)
    assert_true(out_unk.is_failure())
    var saw_unknown = False
    try:
        var r = out_unk^.take()
        _ = r^
    except mer_err:
        saw_unknown = mer_err.is_commit_outcome_unknown()
    assert_true(saw_unknown)
    var unk_entries = read_trace_entries(trace_unk)
    assert_equal(len(unk_entries), 1)
    assert_equal(unk_entries[0], "uncertain")
    _ = trace_unk^

    assert_equal(mem.assert_zero_leaks(), 0)
    _ = mem^


def main() raises:
    test_tween_pipeline_and_excview_recovery()
    test_lazy_env_first_tween_and_tween_factory()
    test_invoke_subrequest_lifo_parent_restoration()
    test_lossless_live_env_excview()
    test_lifecycle_events_comptime_skip_and_callbacks()
    test_request_methods_reified_slots_and_mer_retry_tween()
    print("test_mer_tweens_events: ALL PASSED")
