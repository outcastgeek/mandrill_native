"""Active-operation tracking wrapping HTTP routes with `OperationGuard`, `env.clock()`, and OTel latency."""

from effect import AtomicRef, Effect, EffectConstruction, Exit
from effect.core.capture import UnsafeAuditedCapture
from asgi import TokioSleepingClock
from effect_otel import OtelMetricRecorder
from effect_server_web import OperationGuard
from mer import MerError, MerResponse
from ..budget import METRIC_REQUEST_LATENCY
from ..env import CafeEnv
from .errors import CafeError, clock_us


struct _OpTimerCap(Movable, UnsafeAuditedCapture):
    var guard_ref: Optional[AtomicRef[Optional[OperationGuard]]]
    var recorder: Optional[OtelMetricRecorder]
    var clk: TokioSleepingClock
    var start_us: UInt64

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var guard_ref: Optional[AtomicRef[Optional[OperationGuard]]],
        var recorder: Optional[OtelMetricRecorder],
        var clk: TokioSleepingClock,
        start_us: UInt64,
    ):
        self.guard_ref = guard_ref^
        self.recorder = recorder^
        self.clk = clk^
        self.start_us = start_us


def _complete_op_timer(
    cap: _OpTimerCap, var exit: Exit[MerResponse, MerError[CafeError]]
) -> Exit[MerResponse, MerError[CafeError]]:
    var end_us = clock_us(cap.clk)
    var elapsed_us = (
        end_us - cap.start_us if end_us >= cap.start_us else UInt64(0)
    )
    var ok = exit.is_success()
    if case .some(ref gref) = cap.guard_ref:

        def complete_guard(
            mut opt: Optional[OperationGuard],
        ) {elapsed_us, ok} -> NoneType:
            if opt:
                opt.take().complete(elapsed_us, ok)
            return None

        _ = gref.modify_in_place_now(complete_guard)
    if case .some(ref rec) = cap.recorder:
        try:
            rec.record_native_u64(
                METRIC_REQUEST_LATENCY().to_spec(), elapsed_us // UInt64(1000)
            )
        except otel_err:
            _ = otel_err
    return exit^


def wrap_tracked_http_effect(
    c: EffectConstruction[MerError[CafeError], CafeEnv],
    mut env: CafeEnv,
    var route_eff: Effect[MerResponse, MerError[CafeError], CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Attach a live `OperationGuard` (via `AtomicRef`) and OTel latency sample.
    """
    var guard_ref_opt: Optional[AtomicRef[Optional[OperationGuard]]] = None
    try:
        var op_guard = env.tracker().begin()
        var prep = AtomicRef[Optional[OperationGuard]].prepare(
            env.control_memory(), Optional(op_guard^)
        )
        if prep.is_success():
            try:
                guard_ref_opt = Optional(prep^.take())
            except refusal:
                _ = refusal^
    except web_err:
        _ = web_err^

    var rec_opt: Optional[OtelMetricRecorder] = None
    try:
        rec_opt = Optional(env.metric_recorder().try_clone())
    except mem_err:
        _ = mem_err

    var clk: TokioSleepingClock
    try:
        clk = env.clock().try_clone()
    except mem_err:
        _ = mem_err
        return route_eff^

    var start_us = clock_us(clk)
    return route_eff^.fold_exit_with_storage[
        _OpTimerCap, MerResponse, MerError[CafeError], _complete_op_timer
    ](c, _OpTimerCap(guard_ref_opt^, rec_opt^, clk^, start_us))
