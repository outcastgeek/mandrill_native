"""Pure-Mojo Phase 5 unit tests for `@mpkgs/mer` Effectful Tweens (`INGRESS -> EXCVIEW -> MAIN`),
Lifecycle Events (`ApplicationCreated`..`NewResponse`), zero-cost `comptime` subscriber skip,
FIFO response callbacks, and unconditional `effect.ensuring` finished callbacks.
"""

from std.collections import List
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    AtomicRef,
    CACHE_LINE_ALIGNMENT,
    Defect,
    Effect,
    FailurePolicy,
    FailureReason,
    Finalization,
    HasMemory,
    MemoryPlan,
    Outcome,
    Partition,
    PreparedMemory,
    ProviderFailure,
    Refusal,
    RegionAllocator,
    RegionKey,
    RunCancellation,
    owned_run,
)
from effect.core.capture import UnsafeAuditedCapture
from mer.config import MER_EXT_NONE, MerConfig
from mer.http import HttpError, MerError, MerRequest, MerResponse
from mer.views import MerHandler
from mer.tweens import (
    EXCVIEW,
    INGRESS,
    MAIN,
    MerTweenPipeline,
    TweenOrder2,
    TweenPipeline2,
    TweenPipelineWithExcview,
    assert_tween_pipeline_matches_config,
    default_mer_error_recovery,
    excview_tween,
    excview_tween_sync,
    identity_tween,
    pipe_tweens,
    sorted_tween_specs,
)
from mer.events import (
    ApplicationCreatedEvent,
    BeforeRenderEvent,
    BeforeTraversalEvent,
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
    NewRequestEvent,
    NewResponseEvent,
    attach_callbacks,
    has_configured_subscribers,
    notify_before_render_if_configured,
)


struct _TraceLog(Movable, UnsafeAuditedCapture):
    var entries: List[String]

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.entries = List[String]()

    def push(mut self, entry: StaticString):
        self.entries.append(String(entry))


struct _TestEnv(HasMemory, Movable, UnsafeAuditedCapture):
    var mem: PreparedMemory
    var log: AtomicRef[_TraceLog]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self, var mem: PreparedMemory, var log: AtomicRef[_TraceLog]
    ):
        self.mem = mem^
        self.log = log^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


struct _TestFailurePolicy(
    Copyable, FailurePolicy, Movable, UnsafeAuditedCapture
):
    comptime E = MerError[NoneType]

    def __init__(out self):
        pass

    @staticmethod
    def audit_capture():
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return MerError[NoneType].from_memory(reason.memory_error())

    def interruption(self) -> Self.E:
        return MerError[NoneType].config(String("interrupted"))

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        _ = reason
        return MerError[NoneType].config(String("provider_failure"))

    def defect(self, var reason: Defect) -> Self.E:
        _ = reason^
        return MerError[NoneType].http(HttpError.internal_server_error())

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        _ = reason^
        return MerError[NoneType].config(String("finalization"))


struct _SegCtrl:
    pass


struct _SegPay:
    pass


def _outer_tween(
    mut req: MerRequest[_TestEnv], next: MerHandler[NoneType, _TestEnv]
) -> Effect[MerResponse, MerError[NoneType], _TestEnv]:
    req.response.set_header(String("X-Outer-Tween"), String("yes"))
    return next(req)


def _inner_tween(
    mut req: MerRequest[_TestEnv], next: MerHandler[NoneType, _TestEnv]
) -> Effect[MerResponse, MerError[NoneType], _TestEnv]:
    req.response.set_header(String("X-Inner-Tween"), String("yes"))
    return next(req)


def _failing_404_view(
    mut req: MerRequest[_TestEnv],
) -> Effect[MerResponse, MerError[NoneType], _TestEnv]:
    return req.http_error[MerResponse, NoneType](
        HttpError.not_found(String("missing item"))
    )


def _push_resp_cb_1(mut log: _TraceLog) -> NoneType:
    log.push("resp_cb_1")
    return None


def _push_resp_cb_2(mut log: _TraceLog) -> NoneType:
    log.push("resp_cb_2")
    return None


def _push_fin_cb_1(mut log: _TraceLog) -> NoneType:
    log.push("fin_cb_1")
    return None


def _push_fin_cb_2(mut log: _TraceLog) -> NoneType:
    log.push("fin_cb_2")
    return None


def _prepare_trace_log(ctrl: PreparedMemory) raises -> AtomicRef[_TraceLog]:
    var out = AtomicRef[_TraceLog].prepare(ctrl, _TraceLog())
    try:
        return out^.take()
    except ref_err:
        _ = ref_err^
        raise Error("AtomicRef[_TraceLog].prepare refused")


def _snapshot_log(log: _TraceLog) -> List[String]:
    return log.entries.copy()


def _ok_view(
    mut req: MerRequest[_TestEnv],
) -> Effect[MerResponse, MerError[NoneType], _TestEnv]:
    var resp = MerResponse.text(String("ok-body")).merge_draft(req.response)
    return req.succeed[MerResponse, NoneType](resp^)


def _custom_notfound_recover(var err: MerError[NoneType]) -> MerResponse:
    if err.is_not_found():
        return MerResponse.text(String("custom-404"), UInt16(404))
    return default_mer_error_recovery[NoneType, _TestEnv](err^)


def _sub_before_render(mut ev: BeforeRenderEvent):
    ev.set(String("app_title"), String("Mer Demo"))


def _sub_new_response(ev: NewResponseEvent, mut resp: MerResponse):
    _ = ev
    resp = resp^.set_header(String("X-Event-NewResponse"), String("fired"))


def _resp_cb_1(mut resp: MerResponse, mut env: _TestEnv):
    resp = resp^.set_header(String("X-Callback-1"), String("first"))
    _ = env.log.modify_in_place_now(_push_resp_cb_1)


def _resp_cb_2(mut resp: MerResponse, mut env: _TestEnv):
    resp = resp^.set_header(String("X-Callback-2"), String("second"))
    _ = env.log.modify_in_place_now(_push_resp_cb_2)


def _fin_cb_1(mut env: _TestEnv):
    _ = env.log.modify_in_place_now(_push_fin_cb_1)


def _fin_cb_2(mut env: _TestEnv):
    _ = env.log.modify_in_place_now(_push_fin_cb_2)


struct _SubMarker:
    pass


struct _T1Marker:
    pass


struct _T2Marker:
    pass


def test_tween_pipeline_and_excview_recovery() raises:
    comptime CFG = (
        MerConfig()
        .add_tween["outer", _T1Marker, under=INGRESS, over=EXCVIEW]()
        .add_tween["inner", _T2Marker, under=EXCVIEW, over=MAIN]()
        .commit()
    )
    assert_tween_pipeline_matches_config[
        type_of(CFG), TweenOrder2["outer", "inner"]
    ]()
    var specs = sorted_tween_specs[type_of(CFG)]()
    assert_equal(len(specs), 2)
    assert_equal(specs[0].name, "outer")
    assert_equal(specs[1].name, "inner")

    var plan = MemoryPlan(512 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_SegCtrl](64, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_SegPay](32, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var ctrl = ctrl_reg.select(RegionKey[_SegCtrl]()).try_clone()
    var pay = RegionAllocator(pay_reg.select(RegionKey[_SegPay]()).try_clone())
    var log_slot = _prepare_trace_log(ctrl)

    # 1. Pipeline with EXCVIEW recovers expected 404 MerError cleanly!
    comptime Pipe = TweenPipelineWithExcview[
        NoneType,
        _TestEnv,
        _outer_tween,
        excview_tween[NoneType, _TestEnv],
        _inner_tween,
        _failing_404_view,
    ]
    var req1 = MerRequest[_TestEnv].dummy(
        String("GET"), String("/missing"), ctrl.try_clone(), pay.try_clone()
    )
    var eff1 = Pipe.call(req1)
    var env1 = _TestEnv(ctrl.try_clone(), log_slot.try_clone())
    var out1 = eff1.run(env1, _TestFailurePolicy())
    assert_true(out1.is_success())
    var resp1 = out1^.take()
    assert_equal(resp1.status_code, UInt16(404))

    # 2. Custom sync excview recovery returns custom 404 body!
    var req2 = MerRequest[_TestEnv].dummy(
        String("GET"), String("/missing"), ctrl.try_clone(), pay.try_clone()
    )
    var eff2 = excview_tween_sync[
        NoneType, _TestEnv, _custom_notfound_recover, _failing_404_view
    ](req2)
    var env2 = _TestEnv(ctrl.try_clone(), log_slot.try_clone())
    var out2 = eff2.run(env2, _TestFailurePolicy())
    assert_true(out2.is_success())
    var resp2 = out2^.take()
    assert_equal(resp2.status_code, UInt16(404))
    assert_equal(resp2.body_text, "custom-404")

    # 3. Success path passes through outer -> excview -> inner -> ok_view
    comptime OkPipe = TweenPipelineWithExcview[
        NoneType,
        _TestEnv,
        _outer_tween,
        excview_tween[NoneType, _TestEnv],
        _inner_tween,
        _ok_view,
    ]
    var req3 = MerRequest[_TestEnv].dummy(
        String("GET"), String("/ok"), ctrl.try_clone(), pay.try_clone()
    )
    var eff3 = OkPipe.call(req3)
    var env3 = _TestEnv(ctrl.try_clone(), log_slot.try_clone())
    var out3 = eff3.run(env3, _TestFailurePolicy())
    assert_true(out3.is_success())
    var resp3 = out3^.take()
    assert_equal(resp3.status_code, UInt16(200))
    assert_equal(resp3.header(StaticString("X-Outer-Tween")).value(), "yes")
    assert_equal(resp3.header(StaticString("X-Inner-Tween")).value(), "yes")

    _ = log_slot^
    _ = sealed^


def test_lifecycle_events_comptime_skip_and_callbacks() raises:
    comptime EmptySubCfg = MerConfig().add_route["home", "/"]().commit()
    comptime WithSubCfg = (
        MerConfig()
        .add_route["home", "/"]()
        .add_subscriber[EVENT_BEFORE_RENDER, _SubMarker]()
        .commit()
    )
    comptime assert not has_configured_subscribers[
        type_of(EmptySubCfg), EVENT_BEFORE_RENDER
    ]()
    comptime assert has_configured_subscribers[
        type_of(WithSubCfg), EVENT_BEFORE_RENDER
    ]()

    var reg = MerSubscriberRegistry[_TestEnv]()
    reg.add_before_render(_sub_before_render)
    reg.add_new_response(_sub_new_response)

    var br_ev = BeforeRenderEvent(
        String("html"),
        String(""),
        String("root"),
        String("home"),
        MerRenderGlobals(),
    )
    # Zero-cost skip when not configured:
    notify_before_render_if_configured[type_of(EmptySubCfg)](reg, br_ev)
    assert_false(br_ev.contains(String("app_title")))
    # Fires when configured:
    notify_before_render_if_configured[type_of(WithSubCfg)](reg, br_ev)
    assert_true(br_ev.contains(String("app_title")))
    assert_equal(br_ev.get(String("app_title")).value(), "Mer Demo")

    var plan = MemoryPlan(512 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_SegCtrl](64, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_SegPay](32, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var ctrl = ctrl_reg.select(RegionKey[_SegCtrl]()).try_clone()
    var pay = RegionAllocator(pay_reg.select(RegionKey[_SegPay]()).try_clone())

    # Success path: response_callbacks run FIFO, THEN finished_callbacks run FIFO via `ensuring`
    var log_ok = _prepare_trace_log(ctrl)
    var req_ok = MerRequest[_TestEnv].dummy(
        String("GET"), String("/"), ctrl.try_clone(), pay.try_clone()
    )
    var cbs_ok = MerCallbackQueue[_TestEnv]()
    cbs_ok.add_response_callback(_resp_cb_1)
    cbs_ok.add_response_callback(_resp_cb_2)
    cbs_ok.add_finished_callback(_fin_cb_1)
    cbs_ok.add_finished_callback(_fin_cb_2)

    var eff_ok = attach_callbacks[NoneType, _TestEnv](
        _ok_view(req_ok), cbs_ok^, ctrl.try_clone()
    )
    var env_ok = _TestEnv(ctrl.try_clone(), log_ok.try_clone())
    var out_ok = eff_ok.run(env_ok, _TestFailurePolicy())
    assert_true(out_ok.is_success())
    var resp_ok = out_ok^.take()
    assert_equal(resp_ok.header(StaticString("X-Callback-1")).value(), "first")
    assert_equal(resp_ok.header(StaticString("X-Callback-2")).value(), "second")
    var entries_ok = log_ok.with_now(_snapshot_log)
    assert_equal(len(entries_ok), 4)
    assert_equal(entries_ok[0], "resp_cb_1")
    assert_equal(entries_ok[1], "resp_cb_2")
    assert_equal(entries_ok[2], "fin_cb_1")
    assert_equal(entries_ok[3], "fin_cb_2")

    # Failure path: response_callbacks MUST NOT run, finished_callbacks MUST run via `ensuring`!
    var log_err = _prepare_trace_log(ctrl)
    var req_err = MerRequest[_TestEnv].dummy(
        String("GET"), String("/fail"), ctrl.try_clone(), pay.try_clone()
    )
    var cbs_err = MerCallbackQueue[_TestEnv]()
    cbs_err.add_response_callback(_resp_cb_1)
    cbs_err.add_finished_callback(_fin_cb_1)
    cbs_err.add_finished_callback(_fin_cb_2)

    var eff_err = attach_callbacks[NoneType, _TestEnv](
        _failing_404_view(req_err), cbs_err^, ctrl.try_clone()
    )
    var env_err = _TestEnv(ctrl.try_clone(), log_err.try_clone())
    var out_err = eff_err.run(env_err, _TestFailurePolicy())
    assert_false(out_err.is_success())
    var entries_err = log_err.with_now(_snapshot_log)
    assert_equal(len(entries_err), 2)
    assert_equal(entries_err[0], "fin_cb_1")
    assert_equal(entries_err[1], "fin_cb_2")

    _ = log_ok^
    _ = log_err^
    _ = sealed^


def main() raises:
    test_tween_pipeline_and_excview_recovery()
    test_lifecycle_events_comptime_skip_and_callbacks()
    print("test_mer_tweens_events: ALL PASSED")
