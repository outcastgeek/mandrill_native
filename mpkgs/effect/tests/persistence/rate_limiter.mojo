"""Selected-R fixed/token/adaptive accounting, authored assertions only."""
from effect.persistence.rate_limiter import (
    RateLimiter,
    RateLimitError,
    MemoryRateLimitStore,
    HasRateLimitStore,
)
from effect.persistence.rate_limit.policy import (
    PositiveRate,
    RateLimitPeriod,
    RateLimitPolicy,
    RateLimitDecision,
    RateLimitStoreCapacity,
    MemoryRateLimitError,
    AdaptiveWindowPolicy,
    AdaptiveSignal,
    AdaptiveFeedback,
    FeedbackOutcome,
)
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    KeySegmentRef,
    KeySegments,
    StableKey,
)
from effect.core.computation import HasMemory, EffectConstruction, Effect, Exit
from effect.core.outcome import Outcome, Defect
from effect.core.defect import LibraryDefect
from effect.memory.storage import PreparedMemory, MemoryError
from effect.time.duration import UtcMillis
from std.testing import assert_true, assert_equal


struct Domain(KeyDomain):
    comptime TAG = "rate-fixture"


@fieldwise_init
struct Env(HasMemory, HasRateLimitStore):
    comptime Store = MemoryRateLimitStore
    var controls: PreparedMemory
    var store: Self.Store

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def rate_limit_store(ref self) -> ref[self] Self.Store:
        return self.store


from std.utils import Variant


@fieldwise_init
struct ApplicationError(Movable):
    var cause: Variant[RateLimitError[MemoryRateLimitError], MemoryError]


def memory(error: MemoryError) -> ApplicationError:
    return ApplicationError(error.copy())


def rate_error(
    var error: RateLimitError[MemoryRateLimitError],
) -> ApplicationError:
    return ApplicationError(error^)


def key(
    namespace: KeyNamespace[Domain], controls: PreparedMemory, value: UInt64
) raises -> StableKey[Domain]:
    var parts = KeySegments[ImmStaticOrigin, 1](
        [KeySegmentRef[ImmStaticOrigin].number(value)]
    )
    return StableKey[Domain].new(namespace, parts, controls)


def main() raises:
    var controls = PreparedMemory(1024, 65536)
    var ns = KeyNamespace[Domain]("limits", controls)
    var env = Env(
        controls.try_clone(),
        MemoryRateLimitStore.new(RateLimitStoreCapacity.bounded(4), controls),
    )
    var construction = EffectConstruction[ApplicationError, Env](
        controls.try_clone(), memory
    )
    var period = RateLimitPeriod.from_millis(PositiveRate(1000))
    var fixed = RateLimiter[Domain].new(
        RateLimitPolicy.fixed_window(PositiveRate(2), period)
    )
    var first = fixed.acquire_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 1), UtcMillis(-1), PositiveRate(2)
    )
    var first_exit = first._unsafe_run_exit(env)
    var result: RateLimitDecision
    try:
        result = first_exit^.take()
    except:
        raise Error("fixed acquire")
    assert_true(result.is_allowed())
    var next = fixed.acquire_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 1), UtcMillis(0), PositiveRate(1)
    )
    var next_exit = next._unsafe_run_exit(env)
    try:
        result = next_exit^.take()
    except:
        raise Error("epoch window")
    assert_equal(result.remaining().value(), UInt64(1))
    var token = RateLimiter[Domain].new(
        RateLimitPolicy.token_bucket(PositiveRate(2), PositiveRate(1), period)
    )
    var minted = token.acquire_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 2), UtcMillis(0), PositiveRate(2)
    )
    var minted_exit = minted._unsafe_run_exit(env)
    try:
        result = minted_exit^.take()
    except:
        raise Error("token acquire")
    assert_true(result.is_allowed())
    var adaptive_policy = AdaptiveWindowPolicy(
        period,
        PositiveRate(1),
        PositiveRate(4),
        PositiveRate(2),
        PositiveRate(1),
        PositiveRate(1),
    )
    var adaptive = RateLimiter[Domain].new(
        RateLimitPolicy.adaptive_window(adaptive_policy)
    )
    var report = AdaptiveFeedback(
        UtcMillis(0), PositiveRate(1), AdaptiveSignal.healthy()
    )
    var feedback = adaptive.feedback_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 3), report
    )
    var feedback_exit = feedback._unsafe_run_exit(env)
    var applied: FeedbackOutcome
    try:
        applied = feedback_exit^.take()
    except:
        raise Error("adaptive feedback")
    assert_true(applied.is_applied())
    assert_equal(applied.current(), UInt64(3))

    var denied = fixed.acquire_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 1), UtcMillis(0), PositiveRate(2)
    )
    result = decision(denied^, env)
    assert_true(result.is_denied())
    assert_equal(result.remaining().value(), UInt64(1))
    assert_equal(result.retry_after().value().seconds(), UInt64(1))
    var impossible = fixed.acquire_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 1), UtcMillis(0), PositiveRate(3)
    )
    result = decision(impossible^, env)
    assert_true(result.is_impossible_cost())
    assert_equal(result.requested().value().value(), UInt64(3))
    assert_equal(result.maximum().value().value(), UInt64(2))
    var fractional = token.acquire_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 2), UtcMillis(500), PositiveRate(1)
    )
    result = decision(fractional^, env)
    assert_true(result.is_denied())
    assert_equal(
        result.retry_after().value().subsec_nanoseconds(), UInt32(500_000_000)
    )
    var refilled = token.acquire_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 2), UtcMillis(1000), PositiveRate(1)
    )
    result = decision(refilled^, env)
    assert_true(result.is_allowed())
    var needs_feedback = adaptive.acquire_mapped[
        Env, ApplicationError, rate_error
    ](construction, key(ns, controls, 3), UtcMillis(0), PositiveRate(4))
    result = decision(needs_feedback^, env)
    assert_true(result.is_adaptation_required())
    assert_equal(result.requested().value().value(), UInt64(4))
    assert_equal(result.current().value().value(), UInt64(3))
    var stale = adaptive.feedback_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 3), report
    )
    applied = feedback_result(stale^, env)
    assert_true(applied.is_ignored_stale())
    assert_equal(applied.current(), UInt64(3))
    var overloaded = AdaptiveFeedback(
        UtcMillis(0), PositiveRate(2), AdaptiveSignal.overloaded()
    )
    var lowering = adaptive.feedback_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 3), overloaded
    )
    applied = feedback_result(lowering^, env)
    assert_equal(applied.current(), UInt64(2))
    var unsupported = fixed.feedback_mapped[Env, ApplicationError, rate_error](
        construction, key(ns, controls, 1), report
    )
    var unsupported_exit = unsupported._unsafe_run_exit(env)
    try:
        _ = unsupported_exit^.take()
    except reason:
        var error: ApplicationError
        try:
            error = reason^.take_expected()
        except:
            raise Error("unsupported feedback cause")
        assert_true(
            error.cause[
                RateLimitError[MemoryRateLimitError]
            ].is_unsupported_feedback()
        )
    from effect.scope.owner import ScopeOwner

    var scope = ScopeOwner[ApplicationError]()
    var layer = MemoryRateLimitStore.layer[Env, ApplicationError, memory](
        RateLimitStoreCapacity.unbounded(), controls
    )
    var built = layer.build(scope, env)
    try:
        var fresh = built^.take()
    except:
        raise Error("rate-store layer")


def decision(
    var program: Effect[RateLimitDecision, ApplicationError, Env], mut env: Env
) raises -> RateLimitDecision:
    var result = program._unsafe_run_exit(env)
    try:
        return result^.take()
    except:
        raise Error("rate decision")


def feedback_result(
    var program: Effect[FeedbackOutcome, ApplicationError, Env], mut env: Env
) raises -> FeedbackOutcome:
    var result = program._unsafe_run_exit(env)
    try:
        return result^.take()
    except:
        raise Error("feedback result")


# Identity-wrapper route accepts the caller's selected capacity policy, keeping
# that application decision outside the provider's four source error cases.
@export
def identity_route(
    var key: StableKey[Domain],
    positive: PositiveRate,
    construction: EffectConstruction[RateLimitError[MemoryRateLimitError], Env],
    mut env: Env,
) -> Exit[RateLimitDecision, RateLimitError[MemoryRateLimitError]]:
    var period = RateLimitPeriod.from_millis(positive)
    var rule = RateLimiter[Domain].new(
        RateLimitPolicy.fixed_window(positive, period)
    )
    var program = rule.acquire[Env](construction, key^, UtcMillis(0), positive)
    return program._unsafe_run_exit(env)
