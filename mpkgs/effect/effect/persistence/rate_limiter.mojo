"""Cold domain-typed rate rules over the store selected by the executing R."""
from std.utils import Variant
from .rate_limit.policy import *
from .rate_limit.provider import RateLimitStore, HasRateLimitStore
from .rate_limit.memory import MemoryRateLimitStore
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import FailureReason
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..data.primary_key import StableKey, KeyDomain
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    BufferLease,
)
from ..runtime.poll import RunContext


@fieldwise_init
struct _Unsupported(Movable):
    pass


@fieldwise_init
struct _Uncertain[B: Movable & Deinitable](Movable):
    var source: Self.B

    def take(deinit self) -> Self.B:
        return self.source^


struct RateLimitError[B: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Unsupported, _Uncertain[Self.B]]

    def __init__(out self, var arm: Variant[_Unsupported, _Uncertain[Self.B]]):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()

    @staticmethod
    def unsupported_feedback() -> Self:
        return Self(_Unsupported())

    @staticmethod
    def uncertain(var source: Self.B) -> Self:
        return Self(_Uncertain[Self.B](source^))

    def is_unsupported_feedback(self) -> Bool:
        return self._arm.isa[_Unsupported]()

    def take_uncertain(deinit self) -> Optional[Self.B]:
        if self.is_unsupported_feedback():
            return None
        return self._arm^.unwrap[_Uncertain[Self.B]]().take()

    def into_parts(deinit self) -> Variant[_Unsupported, _Uncertain[Self.B]]:
        return self._arm^


def _uncertain[
    B: Movable & Deinitable
](none: NoneType, var error: B) -> RateLimitError[B]:
    return .uncertain(error^)


@fieldwise_init
struct _Acquire(Movable, UnsafeAuditedCapture):
    var key: SharedSlot[BufferLease]
    var policy: RateLimitPolicy
    var now: UtcMillis
    var cost: PositiveRate

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[BufferLease]]()
        require_owned_capture[RateLimitPolicy]()


@fieldwise_init
struct _FeedbackInput(Movable, UnsafeAuditedCapture):
    var key: SharedSlot[BufferLease]
    var policy: AdaptiveWindowPolicy
    var report: AdaptiveFeedback

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[BufferLease]]()
        require_owned_capture[AdaptiveFeedback]()


def _acquire[
    R: HasMemory & HasRateLimitStore
](
    capture: SharedSlot[_Acquire], mut env: R, context: RunContext
) raises MemoryError -> R.Store.Acquire:
    comptime assert R.Store.Acquire.A == RateLimitDecision
    comptime assert R.Store.Acquire.E == FailureReason[R.Store.Error]
    ref data = capture.value()
    return env.rate_limit_store().acquire(
        data.key.try_clone(), data.policy, data.now, data.cost, env.memory()
    )


def _feedback[
    R: HasMemory & HasRateLimitStore
](
    capture: SharedSlot[_FeedbackInput], mut env: R, context: RunContext
) raises MemoryError -> R.Store.Feedback:
    comptime assert R.Store.Feedback.A == FeedbackOutcome
    comptime assert R.Store.Feedback.E == FailureReason[R.Store.Error]
    ref data = capture.value()
    return env.rate_limit_store().feedback(
        data.key.try_clone(), data.policy, data.report, env.memory()
    )


struct RateLimiter[D: KeyDomain](Copyable):
    var _policy: RateLimitPolicy

    def __init__(out self, policy: RateLimitPolicy):
        self._policy = policy.copy()

    def __init__(out self, *, copy: Self):
        self._policy = copy._policy.copy()

    @staticmethod
    def new(policy: RateLimitPolicy) -> Self:
        return Self(policy)

    def policy(self) -> RateLimitPolicy:
        return self._policy.copy()

    def acquire[
        R: HasMemory & HasRateLimitStore
    ](
        self,
        construction: EffectConstruction[RateLimitError[R.Store.Error], R],
        var key: StableKey[Self.D],
        now: UtcMillis,
        cost: PositiveRate,
    ) -> Effect[RateLimitDecision, RateLimitError[R.Store.Error], R]:
        return self.acquire_mapped[
            R, RateLimitError[R.Store.Error], _identity[R.Store.Error]
        ](construction, key^, now, cost)

    def feedback[
        R: HasMemory & HasRateLimitStore
    ](
        self,
        construction: EffectConstruction[RateLimitError[R.Store.Error], R],
        var key: StableKey[Self.D],
        report: AdaptiveFeedback,
    ) -> Effect[FeedbackOutcome, RateLimitError[R.Store.Error], R]:
        return self.feedback_mapped[
            R, RateLimitError[R.Store.Error], _identity[R.Store.Error]
        ](construction, key^, report)

    def acquire_mapped[
        R: HasMemory & HasRateLimitStore,
        T: Movable & Deinitable,
        map: def(var RateLimitError[R.Store.Error]) thin -> T,
    ](
        self,
        construction: EffectConstruction[T, R],
        var key: StableKey[Self.D],
        now: UtcMillis,
        cost: PositiveRate,
    ) -> Effect[RateLimitDecision, T, R]:
        try:
            var input = (
                construction.memory()
                .reserve[_Acquire]()
                .initialize(
                    _Acquire(key^.into_bytes(), self._policy.copy(), now, cost)
                )
                .share()
            )
            var raw = Effect[
                RateLimitDecision, R.Store.Error, R
            ].pending_reason_unclassified[
                SharedSlot[_Acquire], R.Store.Acquire, _acquire[R]
            ](
                input^, construction.memory()
            )
            return raw^.map_error_with_storage[
                NoneType, T, _mapped[R.Store.Error, T, map]
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)

    def feedback_mapped[
        R: HasMemory & HasRateLimitStore,
        T: Movable & Deinitable,
        map: def(var RateLimitError[R.Store.Error]) thin -> T,
    ](
        self,
        construction: EffectConstruction[T, R],
        var key: StableKey[Self.D],
        report: AdaptiveFeedback,
    ) -> Effect[FeedbackOutcome, T, R]:
        if not self._policy.is_adaptive():
            return .from_result_once_with_storage(
                construction, .failure(map(.unsupported_feedback()))
            )
        try:
            var input = (
                construction.memory()
                .reserve[_FeedbackInput]()
                .initialize(
                    _FeedbackInput(
                        key^.into_bytes(),
                        self._policy._arm[AdaptiveWindowPolicy],
                        report.copy(),
                    )
                )
                .share()
            )
            var raw = Effect[
                FeedbackOutcome, R.Store.Error, R
            ].pending_reason_unclassified[
                SharedSlot[_FeedbackInput], R.Store.Feedback, _feedback[R]
            ](
                input^, construction.memory()
            )
            return raw^.map_error_with_storage[
                NoneType, T, _mapped[R.Store.Error, T, map]
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)


def _identity[
    B: Movable & Deinitable
](var error: RateLimitError[B]) -> RateLimitError[B]:
    return error^


def _mapped[
    B: Movable & Deinitable,
    T: Movable & Deinitable,
    map: def(var RateLimitError[B]) thin -> T,
](none: NoneType, var error: B) -> T:
    return map(.uncertain(error^))
