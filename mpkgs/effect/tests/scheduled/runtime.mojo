from std.atomic import Atomic
from std.testing import assert_equal
from effect.time.clock_wait import PreparedClock, ClockSleep, ClockTick
from effect.core.computation import Effect, Exit, _GraphState
from effect.runtime.async_run import start_effect, EffectOperation, RunDriver
from effect.runtime.poll import PendingOperation, RunContext
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    MemoryError,
    Reservation,
)
from effect.memory.frames import RunFrames
from effect.core.outcome import (
    CleanupRecord,
    ReadyCleanup,
    CleanupFailure,
    Defect,
    LibraryDefect,
    FailurePolicy,
    FailureReason,
    Finalization,
    Outcome,
    PrimaryOutcome,
    ProviderFailure,
    Refusal,
)
from effect.time.schedule import Duration, GrowthFactor, Schedule
from effect.time.scheduled import ScheduledEnvironment, retry, repeat


struct Counts(Movable):
    var calls: Atomic[Int64]
    var waits: Atomic[Int64]
    var settled: Atomic[Int64]
    var drops: Atomic[Int64]

    def __init__(out self):
        self.calls = Atomic[Int64](0)
        self.waits = Atomic[Int64](0)
        self.settled = Atomic[Int64](0)
        self.drops = Atomic[Int64](0)


@fieldwise_init
struct Environment(ScheduledEnvironment):
    comptime ClockType = PreparedClock
    var frames: PreparedMemory
    var timing: PreparedClock
    var counts: SharedSlot[Counts]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def retain(self) raises MemoryError -> Self:
        var timing: PreparedClock
        try:
            timing = self.timing.try_clone()
        except error:
            raise MemoryError(
                error.memory_code, error.requested, error.available
            )
        return Self(self.frames.try_clone(), timing^, self.counts.try_clone())


def wait(delay: Duration, mut env: Environment) -> ClockSleep[Int]:
    _ = env.counts._unsafe_mut_pointer()[].waits.fetch_add(1)
    return ClockSleep[Int].prepare(env.timing, env.memory(), delay)


def on_memory(error: MemoryError) -> Int:
    return -error.code


def selected_capacity(error: MemoryError) -> Int:
    return 700 + error.code


def expected(error: Int) -> Int:
    return error


def succeeded() -> Int:
    return 0


def defect(error: Defect) -> Int:
    return error.code


def interrupted() -> Int:
    return -1


def refused(error: Refusal) -> Int:
    return -error.code


def provider(error: ProviderFailure) -> Int:
    return -error.code


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var error: Refusal) -> Int:
        return -error.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, error: ProviderFailure) -> Int:
        return -error.code

    def defect(self, var error: Defect) -> Int:
        if error.kind().reason == LibraryDefect.RunDriverDropped:
            return 33
        return error.code

    def finalization(self, var report: Finalization[Int]) -> Int:
        var primary = report.primary.visit[Int](
            succeeded, expected, defect, interrupted, refused, provider
        )
        var errors = 0
        while case .some(var failure) = report.cleanups.pop():
            errors = errors * 100 + failure.visit[Int](
                expected, defect, interrupted, refused, provider
            )
        return primary * 10000 + errors


def failing_then_success(
    capture: Int, mut env: Environment
) -> Outcome[Int, Int]:
    var index = Int(env.counts._unsafe_mut_pointer()[].calls.fetch_add(1))
    if index < capture:
        return Outcome[Int, Int].failure(index)
    return Outcome[Int, Int].success(index)


def failing(capture: Int, mut env: Environment) -> Outcome[Int, Int]:
    var index = Int(env.counts._unsafe_mut_pointer()[].calls.fetch_add(1))
    return Outcome[Int, Int].failure(index + capture)


def successful(capture: Int, mut env: Environment) -> Outcome[Int, Int]:
    var index = Int(env.counts._unsafe_mut_pointer()[].calls.fetch_add(1))
    return Outcome[Int, Int].success(index + capture)


def defected(capture: Int, mut env: Environment) -> Exit[Int, Int]:
    _ = env.counts._unsafe_mut_pointer()[].calls.fetch_add(1)
    return Exit[Int, Int].failure(
        FailureReason[Int].defected(Defect(capture, "source defect"))
    )


def finalized(capture: Int, mut env: Environment) -> Exit[Int, Int]:
    try:
        var cleanup = env.memory().reserve[CleanupRecord[Int]]()
        var later = env.memory().reserve[CleanupRecord[Int]]()
        _ = env.counts._unsafe_mut_pointer()[].calls.fetch_add(1)
        var report = Finalization[Int](
            PrimaryOutcome[Int].failed(capture),
            ReadyCleanup[Int](cleanup^, CleanupFailure[Int].failure(9)),
        )
        report.append_cleanup(
            ReadyCleanup[Int](later^, CleanupFailure[Int].failure(11))
        )
        return Exit[Int, Int].failure(
            FailureReason[Int].finalization_failed(report^)
        )
    except error:
        return Exit[Int, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def reset(mut env: Environment):
    env.counts._unsafe_mut_pointer()[].calls.store(0)
    env.counts._unsafe_mut_pointer()[].waits.store(0)
    env.counts._unsafe_mut_pointer()[].settled.store(0)
    env.counts._unsafe_mut_pointer()[].drops.store(0)


def failure_of(var value: Outcome[Int, Int]) raises -> Int:
    if value.is_success():
        raise Error("expected failure channel")
    try:
        _ = value^.take()
    except error:
        return error
    raise Error("failure was not transferred")


def success_of(var value: Outcome[Int, Int]) raises -> Int:
    try:
        return value^.take()
    except error:
        raise Error("expected success channel")


def raw_success(var value: Exit[Int, Int]) raises -> Int:
    try:
        return value^.take()
    except reason:
        raise Error("expected raw success channel")


def raw_interrupted(var value: Exit[Int, Int]) -> Bool:
    try:
        _ = value^.take()
    except reason:
        try:
            var primary = reason^.into_primary()
            return primary.is_interrupted()
        except compound:
            _ = compound
    return False


def main() raises:
    var construction = PreparedMemory(64, 4096)
    var frames = PreparedMemory(16, 4096)
    var counts = frames.reserve[Counts]().initialize(Counts()).share()
    var clock = PreparedClock(frames)
    var env = Environment(frames^, clock^, counts^)
    var policy = Policy()
    var source = Effect[Int, Int, Environment].leaf[
        Int, failing_then_success, on_memory
    ](2, construction)
    var retried = retry[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](source^, Schedule.recurs(2), construction)
    assert_equal(env.counts.value().calls.load(), 0)
    assert_equal(env.counts.value().waits.load(), 0)
    assert_equal(success_of(retried.run(env, policy)), 2)
    assert_equal(env.counts.value().calls.load(), 3)
    assert_equal(env.counts.value().waits.load(), 2)
    assert_equal(env.frames.usage().active, 2)
    reset(env)
    assert_equal(success_of(retried.run(env, policy)), 2)
    assert_equal(env.counts.value().calls.load(), 3)
    reset(env)
    var forever = Effect[Int, Int, Environment].leaf[Int, failing, on_memory](
        0, construction
    )
    var exhausted = retry[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](forever^, Schedule.recurs(2), construction)
    assert_equal(failure_of(exhausted.run(env, policy)), 2)
    assert_equal(env.counts.value().calls.load(), 3)
    reset(env)
    var success = Effect[Int, Int, Environment].leaf[
        Int, successful, on_memory
    ](0, construction)
    var repeated = repeat[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](success^, Schedule.recurs(2), construction)
    assert_equal(success_of(repeated.run(env, policy)), 2)
    assert_equal(env.counts.value().calls.load(), 3)
    reset(env)
    var failed_repeat_source = Effect[Int, Int, Environment].leaf[
        Int, failing, on_memory
    ](5, construction)
    var failed_repeat = repeat[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](failed_repeat_source^, Schedule.recurs(2), construction)
    assert_equal(failure_of(failed_repeat.run(env, policy)), 5)
    assert_equal(env.counts.value().calls.load(), 1)
    assert_equal(env.counts.value().waits.load(), 0)
    reset(env)
    var die = Effect[Int, Int, Environment].leaf_reason[
        Int, defected, on_memory
    ](17, construction)
    var no_retry = retry[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](die^, Schedule.recurs(2), construction)
    assert_equal(failure_of(no_retry.run(env, policy)), 17)
    assert_equal(env.counts.value().calls.load(), 1)
    assert_equal(env.counts.value().waits.load(), 0)
    reset(env)
    var compound = Effect[Int, Int, Environment].leaf_reason[
        Int, finalized, on_memory
    ](7, construction)
    var retained = retry[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](compound^, Schedule.recurs(2), construction)
    assert_equal(failure_of(retained.run(env, policy)), 70911)
    assert_equal(env.counts.value().calls.load(), 1)
    reset(env)
    var overflow_source = Effect[Int, Int, Environment].leaf[
        Int, failing, on_memory
    ](13, construction)
    var factor: GrowthFactor
    try:
        factor = GrowthFactor(2)
    except error:
        raise Error("valid factor rejected")
    var overflow = retry[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](
        overflow_source^,
        Schedule.exponential(Duration.maximum(), factor),
        construction,
    )
    assert_equal(failure_of(overflow.run(env, policy)), 130002)
    assert_equal(env.counts.value().calls.load(), 1)
    assert_equal(env.counts.value().waits.load(), 0)
    assert_equal(env.frames.usage().active, 2)
    test_delayed()
    test_cancelled_delay()
    test_cancelled_source_settles()
    test_refusal_and_recovery()
    test_move_only_success()
    test_move_only_error()
    test_bounded_many_attempts()
    test_public_delayed_driver()
    test_driver_loss_settles_nested_source()
    test_driver_loss_unlinks_delay()
    test_repeated_tick_source()
    print("scheduled runtime passed")


def make_environment(capacity: Int = 16) raises -> Environment:
    var frames = PreparedMemory(capacity, 4096)
    var counts = frames.reserve[Counts]().initialize(Counts()).share()
    var clock = PreparedClock(frames)
    return Environment(frames^, clock^, counts^)


def test_delayed() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment()
    var source = Effect[Int, Int, Environment].leaf[
        Int, failing_then_success, on_memory
    ](2, construction)
    var recipe = retry[Int, Int, Environment, ClockSleep[Int], wait, on_memory](
        source^, Schedule.spaced(Duration(2)), construction
    )
    var state = _GraphState[Int, Int, Environment]()
    var context = RunContext()
    var ready: Optional[Exit[Int, Int]] = None
    for _ in range(32):
        ready = state._unsafe_poll(recipe, env, context)
        if env.timing.pending() == 1:
            break
    assert_equal(env.timing.pending(), 1)
    assert_equal(env.counts.value().calls.load(), 1)
    var advance = env.timing.advance(env.frames, Duration(4))
    var advanced = False
    for _ in range(64):
        if not advanced:
            advanced = advance.poll()
        if not ready:
            ready = state._unsafe_poll(recipe, env, context)
        if advanced and ready:
            break
    assert_equal(advanced, True)
    assert_equal(Bool(ready), True)
    assert_equal(raw_success(ready.take()), 2)
    assert_equal(env.counts.value().calls.load(), 3)
    assert_equal(env.timing.now(), Duration(4))
    assert_equal(env.timing.pending(), 0)
    _ = advance^
    _ = state^
    assert_equal(env.frames.usage().active, 2)


def test_cancelled_delay() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment()
    var source = Effect[Int, Int, Environment].leaf[Int, failing, on_memory](
        5, construction
    )
    var recipe = retry[Int, Int, Environment, ClockSleep[Int], wait, on_memory](
        source^, Schedule.spaced(Duration(5)), construction
    )
    var state = _GraphState[Int, Int, Environment]()
    var context = RunContext()
    var ready: Optional[Exit[Int, Int]] = None
    for _ in range(32):
        ready = state._unsafe_poll(recipe, env, context)
        if env.timing.pending() == 1:
            break
    assert_equal(env.timing.pending(), 1)
    context.request_cancel()
    for _ in range(32):
        ready = state._unsafe_poll(recipe, env, context)
        if ready:
            break
    assert_equal(Bool(ready), True)
    assert_equal(env.timing.pending(), 0)
    assert_equal(raw_interrupted(ready.take()), True)
    assert_equal(env.counts.value().calls.load(), 1)
    _ = state^
    assert_equal(env.frames.usage().active, 2)


@fieldwise_init
struct AcceptedSource(PendingOperation, UnsafeAuditedCapture):
    comptime A = Int
    comptime E = FailureReason[Int]
    var counters: Optional[SharedSlot[Counts]]
    var stage: Int
    var cleanup: Optional[Reservation[CleanupRecord[Int]]]

    @staticmethod
    def audit_capture():
        # SAFETY: optional values retain typed counted/unique pool owners;
        # their only payloads are the fixture counters and Int cleanup records.
        require_owned_capture[Counts]()
        require_owned_capture[CleanupRecord[Int]]()

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Int, Int]]:
        if not self.counters:
            return Exit[Int, Int].failure(
                FailureReason[Int].refused(
                    Refusal(0, 0, 0, MemoryError.OwnerLimit)
                )
            )
        if self.stage == 0:
            _ = self.counters.value()._unsafe_mut_pointer()[].calls.fetch_add(1)
            self.stage = 1
            context.request_cancel()
            return None
        _ = self.counters.value()._unsafe_mut_pointer()[].settled.fetch_add(1)
        self.stage = 2
        return Exit[Int, Int].failure(FailureReason[Int].interrupted())

    def cancelled(self) -> FailureReason[Int]:
        return FailureReason[Int].interrupted()

    def driver_lost(self) -> FailureReason[Int]:
        return FailureReason[Int].defected(Defect(1, "accepted source lost"))

    def settle_driver_loss(mut self) -> FailureReason[Int]:
        if self.counters and self.stage == 1:
            _ = (
                self.counters.value()
                ._unsafe_mut_pointer()[]
                .settled.fetch_add(1)
            )
            self.stage = 2
            if self.cleanup:
                return FailureReason[Int].finalization_failed(
                    Finalization[Int](
                        PrimaryOutcome[Int].defected(
                            Defect(1, "source driver lost")
                        ),
                        ReadyCleanup[Int](
                            self.cleanup.take(), CleanupFailure[Int].failure(9)
                        ),
                    )
                )
        return self.driver_lost()


def accepted_source(capture: Int, mut env: Environment) -> AcceptedSource:
    try:
        var cleanup = env.memory().reserve[CleanupRecord[Int]]()
        return AcceptedSource(env.counts.try_clone(), 0, cleanup^)
    except error:
        _ = error
        return AcceptedSource(None, 0, None)


def test_cancelled_source_settles() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment()
    var source = Effect[Int, Int, Environment].pending_reason[
        Int, AcceptedSource, accepted_source, on_memory
    ](0, construction)
    var recipe = retry[Int, Int, Environment, ClockSleep[Int], wait, on_memory](
        source^, Schedule.recurs(2), construction
    )
    assert_equal(failure_of(recipe.run(env, Policy())), -1)
    assert_equal(env.counts.value().calls.load(), 1)
    assert_equal(env.counts.value().settled.load(), 1)
    assert_equal(env.counts.value().waits.load(), 0)
    assert_equal(env.frames.usage().active, 2)


def test_refusal_and_recovery() raises:
    var construction = PreparedMemory(16, 4096)
    var refused_env = make_environment(4)
    var source = Effect[Int, Int, Environment].leaf[
        Int, failing_then_success, on_memory
    ](0, construction)
    var recipe = retry[Int, Int, Environment, ClockSleep[Int], wait, on_memory](
        source^, Schedule.recurs(0), construction
    )
    assert_equal(
        failure_of(recipe.run(refused_env, Policy())), -MemoryError.NoSlot
    )
    assert_equal(refused_env.counts.value().calls.load(), 0)
    assert_equal(refused_env.counts.value().waits.load(), 0)
    assert_equal(refused_env.frames.usage().active, 2)
    var admitted_env = make_environment()
    assert_equal(success_of(recipe.run(admitted_env, Policy())), 0)
    assert_equal(admitted_env.counts.value().calls.load(), 1)
    assert_equal(admitted_env.frames.usage().active, 2)
    # Two persistent owners and the outer pending output/frame fill this pool.
    # Iteration.create then refuses its decision record. That internal refusal
    # uses the scheduling boundary's mapper, independently of Policy.refusal.
    for retry_failure in range(2):
        var internal_source = Effect[Int, Int, Environment].leaf[
            Int, failing_then_success, on_memory
        ](0, construction)
        var internally_refused: Effect[Int, Int, Environment]
        if retry_failure:
            internally_refused = retry[
                Int, Int, Environment, ClockSleep[Int], wait, selected_capacity
            ](internal_source^, Schedule.recurs(0), construction)
        else:
            internally_refused = repeat[
                Int, Int, Environment, ClockSleep[Int], wait, selected_capacity
            ](internal_source^, Schedule.recurs(0), construction)
        var before = refused_env.frames.usage().refusals
        assert_equal(
            failure_of(internally_refused.run(refused_env, Policy())),
            700 + MemoryError.NoSlot,
        )
        assert_equal(refused_env.frames.usage().refusals, before + 1)
        assert_equal(refused_env.counts.value().calls.load(), 0)
        assert_equal(refused_env.counts.value().waits.load(), 0)
        assert_equal(refused_env.frames.usage().active, 2)
    var selected_env = make_environment(2)
    var work = PreparedMemory(16, 4096)
    var cleanup = PreparedMemory(1, 4096)
    var selected_frames = RunFrames(work.try_clone(), cleanup.try_clone())
    var default_attempts = selected_env.frames.usage().attempts
    for retry_failure in range(2):
        var selected_source = Effect[Int, Int, Environment].leaf[
            Int, failing_then_success, on_memory
        ](0, construction)
        var selected_recipe: Effect[Int, Int, Environment]
        if retry_failure:
            selected_recipe = retry[
                Int, Int, Environment, ClockSleep[Int], wait, on_memory
            ](selected_source^, Schedule.recurs(0), construction)
        else:
            selected_recipe = repeat[
                Int, Int, Environment, ClockSleep[Int], wait, on_memory
            ](selected_source^, Schedule.recurs(0), construction)
        var result = selected_recipe.run_with_frames(
            selected_env, selected_frames, Policy()
        )
        assert_equal(success_of(result^), retry_failure)
        assert_equal(selected_env.frames.usage().attempts, default_attempts)
        assert_equal(work.usage().active, 0)
        assert_equal(cleanup.usage().active, 0)
    assert_equal(cleanup.usage().attempts, 2)
    assert_equal(selected_env.counts.value().waits.load(), 0)


@fieldwise_init
struct Owned(Movable):
    var value: Int
    var counts: SharedSlot[Counts]

    def __deinit__(deinit self):
        _ = self.counts._unsafe_mut_pointer()[].drops.fetch_add(1)


def owned_source(capture: Int, mut env: Environment) -> Exit[Owned, Int]:
    try:
        var counts = env.counts.try_clone()
        var index = Int(env.counts._unsafe_mut_pointer()[].calls.fetch_add(1))
        if Int(env.counts.value().drops.load()) != index:
            return Exit[Owned, Int].failure(
                FailureReason[Int].defected(
                    Defect(99, "ordinary output retained into next attempt")
                )
            )
        return Exit[Owned, Int].success(Owned(index, counts^))
    except error:
        return Exit[Owned, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def test_move_only_success() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment()
    var source = Effect[Owned, Int, Environment].leaf_reason[
        Int, owned_source, on_memory
    ](0, construction)
    var recipe = repeat[
        Owned, Int, Environment, ClockSleep[Int], wait, on_memory
    ](source^, Schedule.recurs(2), construction)
    var result = recipe.run(env, Policy())
    assert_equal(result.is_success(), True)
    assert_equal(env.counts.value().calls.load(), 3)
    assert_equal(env.counts.value().drops.load(), 2)
    var final: Owned
    try:
        final = result^.take()
    except error:
        raise Error("owned repeat failed")
    assert_equal(final.value, 2)
    _ = final^
    assert_equal(env.counts.value().drops.load(), 3)
    assert_equal(env.frames.usage().active, 2)


@fieldwise_init
struct MoveError(Movable):
    var value: Int


@fieldwise_init
struct MovePolicy(FailurePolicy):
    comptime E = MoveError

    def refusal(self, var reason: Refusal) -> MoveError:
        return MoveError(-reason.code)

    def interruption(self) -> MoveError:
        return MoveError(-1)

    def provider_failure(self, reason: ProviderFailure) -> MoveError:
        return MoveError(-reason.code)

    def defect(self, var reason: Defect) -> MoveError:
        return MoveError(-reason.code)

    def finalization(self, var report: Finalization[MoveError]) -> MoveError:
        return MoveError(-99)


def move_wait(delay: Duration, mut env: Environment) -> ClockSleep[MoveError]:
    _ = env.counts._unsafe_mut_pointer()[].waits.fetch_add(1)
    return ClockSleep[MoveError].prepare(env.timing, env.memory(), delay)


def move_memory(reason: MemoryError) -> MoveError:
    return MoveError(-reason.code)


def move_failure(capture: Int, mut env: Environment) -> Outcome[Int, MoveError]:
    var index = Int(env.counts._unsafe_mut_pointer()[].calls.fetch_add(1))
    return Outcome[Int, MoveError].failure(MoveError(index))


def test_move_only_error() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment()
    var source = Effect[Int, MoveError, Environment].leaf[
        Int, move_failure, move_memory
    ](0, construction)
    var recipe = retry[
        Int,
        MoveError,
        Environment,
        ClockSleep[MoveError],
        move_wait,
        move_memory,
    ](source^, Schedule.recurs(2), construction)
    var result = recipe.run(env, MovePolicy())
    assert_equal(result.is_failure(), True)
    var observed = -1
    try:
        _ = result^.take()
    except error:
        observed = error.value
    assert_equal(observed, 2)
    assert_equal(env.counts.value().calls.load(), 3)
    assert_equal(env.counts.value().waits.load(), 2)
    assert_equal(env.frames.usage().active, 2)


def test_bounded_many_attempts() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment(8)
    var source = Effect[Int, Int, Environment].leaf[Int, failing, on_memory](
        0, construction
    )
    var recipe = retry[Int, Int, Environment, ClockSleep[Int], wait, on_memory](
        source^, Schedule.recurs(1000), construction
    )
    assert_equal(failure_of(recipe.run(env, Policy())), 1000)
    assert_equal(env.counts.value().calls.load(), 1001)
    assert_equal(env.counts.value().waits.load(), 1000)
    assert_equal(env.frames.usage().active, 2)


def test_public_delayed_driver() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment()
    var frames = env.frames.try_clone()
    var clock = env.timing.try_clone()
    var counts = env.counts.try_clone()
    var source = Effect[Int, Int, Environment].leaf[
        Int, failing_then_success, on_memory
    ](2, construction)
    var recipe = retry[Int, Int, Environment, ClockSleep[Int], wait, on_memory](
        source^, Schedule.spaced(Duration(2)), construction
    )
    var admitted = start_effect(Policy(), recipe^, env^)
    var (driver, observer) = admitted^.take()
    for _ in range(32):
        _ = driver.poll()
        if clock.pending() == 1:
            break
    assert_equal(clock.pending(), 1)
    assert_equal(observer.is_ready(), False)
    var advance = clock.advance(frames, Duration(4))
    var advanced = False
    for _ in range(64):
        if not advanced:
            advanced = advance.poll()
        _ = driver.poll()
        if advanced and observer.is_ready():
            break
    assert_equal(advanced, True)
    assert_equal(observer.is_ready(), True)
    var result = observer.poll()
    assert_equal(success_of(result.take()), 2)
    assert_equal(counts.value().calls.load(), 3)
    assert_equal(clock.pending(), 0)
    assert_equal(observer.publication_count(), 1)
    _ = advance^
    _ = driver^
    _ = observer^
    assert_equal(frames.usage().active, 2)
    _ = counts^
    _ = clock^
    assert_equal(frames.usage().active, 0)


def discard_driver(
    var driver: RunDriver[EffectOperation[Int, Environment, Policy]]
):
    pass


def test_driver_loss_settles_nested_source() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment()
    var frames = env.frames.try_clone()
    var clock = env.timing.try_clone()
    var counts = env.counts.try_clone()
    var source = Effect[Int, Int, Environment].pending_reason[
        Int, AcceptedSource, accepted_source, on_memory
    ](0, construction)
    var recipe = retry[Int, Int, Environment, ClockSleep[Int], wait, on_memory](
        source^, Schedule.recurs(2), construction
    )
    var admitted = start_effect(Policy(), recipe^, env^)
    var (driver, observer) = admitted^.take()
    assert_equal(driver.poll(), False)
    assert_equal(counts.value().calls.load(), 1)
    discard_driver(driver^)
    assert_equal(counts.value().settled.load(), 1)
    assert_equal(observer.is_ready(), True)
    assert_equal(observer.publication_count(), 1)
    var result = observer.poll()
    assert_equal(failure_of(result.take()), 10009)
    assert_equal(clock.pending(), 0)
    _ = observer^
    assert_equal(frames.usage().active, 2)
    _ = counts^
    _ = clock^
    assert_equal(frames.usage().active, 0)


def test_driver_loss_unlinks_delay() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment()
    var frames = env.frames.try_clone()
    var clock = env.timing.try_clone()
    var counts = env.counts.try_clone()
    var source = Effect[Int, Int, Environment].leaf[Int, failing, on_memory](
        13, construction
    )
    var recipe = retry[Int, Int, Environment, ClockSleep[Int], wait, on_memory](
        source^, Schedule.spaced(Duration(5)), construction
    )
    var admitted = start_effect(Policy(), recipe^, env^)
    var (driver, observer) = admitted^.take()
    for _ in range(32):
        _ = driver.poll()
        if clock.pending() == 1:
            break
    assert_equal(clock.pending(), 1)
    discard_driver(driver^)
    assert_equal(clock.pending(), 0)
    assert_equal(counts.value().calls.load(), 1)
    assert_equal(observer.is_ready(), True)
    assert_equal(observer.publication_count(), 1)
    var result = observer.poll()
    assert_equal(failure_of(result.take()), 33)
    _ = observer^
    assert_equal(frames.usage().active, 2)
    _ = counts^
    _ = clock^
    assert_equal(frames.usage().active, 0)


def source_tick(duration: Duration, mut env: Environment) -> ClockSleep[Int]:
    _ = env.counts._unsafe_mut_pointer()[].calls.fetch_add(1)
    return ClockSleep[Int].prepare(env.timing, env.memory(), duration)


def test_repeated_tick_source() raises:
    var construction = PreparedMemory(16, 4096)
    var env = make_environment()
    var frames = env.frames.try_clone()
    var clock = env.timing.try_clone()
    var counts = env.counts.try_clone()
    var source = Effect[ClockTick, Int, Environment].pending_reason[
        Duration, ClockSleep[Int], source_tick, on_memory
    ](Duration(2), construction)
    var recipe = repeat[
        ClockTick, Int, Environment, ClockSleep[Int], wait, on_memory
    ](source^, Schedule.recurs(2), construction)
    var admitted = start_effect(Policy(), recipe^, env^)
    var (driver, observer) = admitted^.take()
    for _ in range(32):
        _ = driver.poll()
        if clock.pending() == 1:
            break
    var advance = clock.advance(frames, Duration(6))
    var advanced = False
    var observed = False
    for _ in range(64):
        if not advanced:
            advanced = advance.poll()
        _ = driver.poll()
        if not observed and observer.is_ready():
            var ready = observer.poll()
            var outcome = ready.take()
            try:
                var tick = outcome^.take()
                _ = tick^
                observed = True
            except error:
                _ = error
        if advanced and observed:
            break
    assert_equal(counts.value().calls.load(), 3)
    assert_equal(advanced, True)
    assert_equal(observed, True)
    assert_equal(clock.now(), Duration(6))
    assert_equal(clock.pending(), 0)
    _ = advance^
    _ = driver^
    _ = observer^
    assert_equal(frames.usage().active, 2)
    _ = counts^
    _ = clock^
    assert_equal(frames.usage().active, 0)
