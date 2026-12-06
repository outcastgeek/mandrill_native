"""Typed schedule input, R-selected jitter, and reusable bounded policy storage."""
from effect import (
    Effect,
    EffectConstruction,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect import MemoryPlan, Partition, RegionKey, PreparedMemory, MemoryError
from effect.concurrent.reference import AtomicRef
from effect.time.schedule import Duration
from effect.time.clock_wait import PreparedClock, ClockSleep
from effect.time.random import Random, HasRandom, UnitInterval
from effect.time.scheduled import ScheduledEnvironment, retry, repeat
from effect import (
    PreparedScheduleTransition,
    unfold_with_storage,
    up_to,
    intersect,
)
from effect import jitter, NonnegativeFactor


struct Work:
    pass


struct Policies:
    pass


struct FinitePolicies:
    pass


@fieldwise_init
struct WorkError(ImplicitlyCopyable):
    var code: Int


def increment(mut value: Int) -> Int:
    value += 1
    return value


@fieldwise_init
struct Samples(Random):
    var calls: AtomicRef[Int]

    def sample(mut self) raises Defect -> UnitInterval:
        _ = self.calls.modify_in_place_now(increment)
        return UnitInterval(0.5)


@fieldwise_init
struct Application(HasRandom, ScheduledEnvironment):
    comptime ClockType = PreparedClock
    comptime RandomType = Samples
    var storage: PreparedMemory
    var policies: PreparedMemory
    var timing: PreparedClock
    var sampling: Samples
    var attempts: AtomicRef[Int]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def random[origin: MutOrigin](ref[origin] self) -> ref[origin] Samples:
        return self.sampling

    def retain(self) raises MemoryError -> Self:
        var timing: PreparedClock
        try:
            timing = self.timing.try_clone()
        except error:
            raise MemoryError(
                error.memory_code, error.requested, error.available
            )
        return Self(
            self.storage.try_clone(),
            self.policies.try_clone(),
            timing^,
            Samples(self.sampling.calls.try_clone()),
            self.attempts.try_clone(),
        )


def capacity(error: MemoryError) -> WorkError:
    return WorkError(-error.code)


struct Errors(FailurePolicy):
    comptime E = WorkError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> WorkError:
        return WorkError(-reason.code)

    def interruption(self) -> WorkError:
        return WorkError(-1)

    def provider_failure(self, reason: ProviderFailure) -> WorkError:
        return WorkError(-2)

    def defect(self, var reason: Defect) -> WorkError:
        return WorkError(-3)

    def finalization(self, var reason: Finalization[WorkError]) -> WorkError:
        return WorkError(-4)


def wait(
    delay: Duration, mut application: Application
) -> ClockSleep[WorkError]:
    return ClockSleep[WorkError].prepare(
        application.timing, application.memory(), delay
    )


def backoff(
    unused: NoneType,
    count: Int,
    input: WorkError,
    elapsed: Duration,
    sample: Optional[UnitInterval],
) -> PreparedScheduleTransition[Int, Int]:
    # Pure transition: output retains the typed domain input's code. Zero delay
    # lets this synchronous consumer use real ClockSleep without a clock driver.
    if count == 2:
        var next: Optional[Tuple[Duration, Int]] = None
        return .success((input.code, next^))
    return .success((input.code, Optional((Duration(), count + 1))))


def transient(
    unused: NoneType,
    count: Int,
    input: WorkError,
    elapsed: Duration,
    sample: Optional[UnitInterval],
) -> PreparedScheduleTransition[Int, Bool]:
    return .success((input.code == 503, Optional((Duration(), count + 1))))


def repetition(
    unused: NoneType,
    count: Int,
    input: Int,
    elapsed: Duration,
    sample: Optional[UnitInterval],
) -> PreparedScheduleTransition[Int, Int]:
    if count == 1:
        var next: Optional[Tuple[Duration, Int]] = None
        return .success((input, next^))
    return .success((input, Optional((Duration(), count + 1))))


def attempt(
    unused: NoneType, mut application: Application
) -> Outcome[Int, WorkError]:
    var number = application.attempts.modify_in_place_now(increment)
    print("cold attempt invoked:", number)
    if number < 3:
        return .failure(WorkError(503))
    return .success(42)


def success(
    unused: NoneType, mut application: Application
) -> Outcome[Int, WorkError]:
    _ = application.attempts.modify_in_place_now(increment)
    return .success(42)


def finite_reuse(memory: PreparedMemory) raises:
    var policy = unfold_with_storage[WorkError, Int, Int, NoneType, backoff](
        memory, 0, None
    )
    var held = policy.step_checked(WorkError(503), Duration())
    try:
        var refused = policy.step_checked(WorkError(503), Duration())
        _ = refused^
    except error:
        print("held continuation fills policy region:", error.code)
    _ = held^
    var available = policy.step_checked(WorkError(503), Duration())
    try:
        var output, next = available^.take()
        print("same policy reusable after continuation release:", output)
        _ = next^
    except defect:
        raise Error("policy transition was invalid")


def main() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var work = plan.partition(Partition[Work](128, 32768))
    var policies = plan.partition(Partition[Policies](64, 8192))
    # One capture, one current state, and one held continuation state.
    var finite = plan.partition(Partition[FinitePolicies](3, 8192))
    var memory = work.select(RegionKey[Work]()).try_clone()
    var attempt_count = AtomicRef[Int].prepare(memory, 0)
    var sample_count = AtomicRef[Int].prepare(memory, 0)
    var attempts: AtomicRef[Int]
    var samples: AtomicRef[Int]
    try:
        attempts = attempt_count^.take()
        samples = sample_count^.take()
    except refusal:
        raise Error("counter preparation refused")
    var application = Application(
        memory.try_clone(),
        policies.select(RegionKey[Policies]()).try_clone(),
        PreparedClock(memory),
        Samples(samples^),
        attempts^,
    )
    var storage = EffectConstruction[WorkError, Application](
        memory.try_clone(), capacity
    )
    var backing = plan^.seal()
    finite_reuse(finite.select(RegionKey[FinitePolicies]()))
    var left = unfold_with_storage[WorkError, Int, Int, NoneType, backoff](
        application.policies, 0, None
    )
    var limited = up_to(application.policies, left^, Duration(1))
    var right = unfold_with_storage[WorkError, Bool, Int, NoneType, transient](
        application.policies, 0, None
    )
    var both = intersect(application.policies, limited^, right^)
    var policy = jitter(
        both^,
        application.policies,
        NonnegativeFactor(0.5),
        NonnegativeFactor(1.5),
    )
    var source = Effect[Int, WorkError, Application]._leaf_with_storage[
        NoneType, attempt
    ](storage, None)
    var retried = retry[
        Int, WorkError, Application, ClockSleep[WorkError], wait, capacity
    ](source^, policy^, memory)
    print("retry recipe constructed; business has not run")
    var result = retried.run(application, Errors())
    try:
        print("retry result:", result^.take())
    except error:
        raise Error(String(t"retry failed with code {error.code}"))
    print(
        "R-selected random samples:",
        application.sampling.calls.with_now(lambda (value: Int) -> Int: value),
    )
    var repeat_policy = unfold_with_storage[
        Int, Int, Int, NoneType, repetition
    ](application.policies, 0, None)
    var successful = Effect[Int, WorkError, Application]._leaf_with_storage[
        NoneType, success
    ](storage, None)
    var repeated = repeat[
        Int, WorkError, Application, ClockSleep[WorkError], wait, capacity
    ](successful^, repeat_policy^, memory)
    var repeated_result = repeated.run(application, Errors())
    try:
        print("typed repeat result:", repeated_result^.take())
    except error:
        raise Error(String(t"repeat failed with code {error.code}"))
    _ = backing^
