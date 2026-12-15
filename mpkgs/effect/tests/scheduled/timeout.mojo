from std.atomic import Atomic
from std.testing import assert_equal, assert_true, assert_false
from effect.core.computation import Effect, Exit, _GraphState
from effect.core.capture import UnsafeAuditedCapture
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    CleanupRecord,
    CleanupFailure,
    ReadyCleanup,
    PrimaryOutcome,
    Finalization,
    classify,
)
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    Reservation,
    MemoryError,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.time.schedule import Duration
from effect.time.clock_wait import PreparedClock, HasPreparedClock
from effect.time.scheduled import ScheduledEnvironment
from effect.time.timeout import timeout
from runtime import Policy


struct Counts(Movable):
    var calls: Atomic[Int64]
    var signals: Atomic[Int64]
    var release: Atomic[Int64]

    def __init__(out self):
        self.calls = Atomic[Int64](0)
        self.signals = Atomic[Int64](0)
        self.release = Atomic[Int64](0)


@fieldwise_init
struct Environment(HasPreparedClock, ScheduledEnvironment):
    comptime ClockType = PreparedClock
    var frames: PreparedMemory
    var timing: PreparedClock
    var counts: SharedSlot[Counts]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def wait_clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def retain(self) raises MemoryError -> Self:
        try:
            var clock = self.timing.try_clone()
            return Self(
                self.frames.try_clone(), clock^, self.counts.try_clone()
            )
        except error:
            _ = error
            raise MemoryError(MemoryError.OwnerLimit)


struct Source(PendingOperation, UnsafeAuditedCapture):
    comptime A = Int
    comptime E = FailureReason[Int]
    var counts: Optional[SharedSlot[Counts]]
    var cleanup: Optional[Reservation[CleanupRecord[Int]]]
    var begun: Bool

    @staticmethod
    def audit_capture():
        # Fixed scalar counter owner plus already-admitted typed cleanup.
        pass

    def __init__(
        out self,
        var counts: Optional[SharedSlot[Counts]],
        var cleanup: Optional[Reservation[CleanupRecord[Int]]],
    ):
        self.counts = counts^
        self.cleanup = cleanup^
        self.begun = False

    def request_interrupt(mut self):
        if self.counts:
            _ = self.counts.value()._unsafe_mut_pointer()[].signals.fetch_add(1)

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Int, Int]]:
        if not self.counts or not self.cleanup:
            return Exit[Int, Int].failure(self.driver_lost())
        if not self.begun:
            _ = self.counts.value()._unsafe_mut_pointer()[].calls.fetch_add(1)
            self.begun = True
        if (
            self.counts.value().value().signals.load() == 0
            or self.counts.value().value().release.load() == 0
        ):
            return None
        return Exit[Int, Int].failure(
            FailureReason[Int].finalization_failed(
                Finalization[Int](
                    PrimaryOutcome[Int].interrupted(),
                    ReadyCleanup[Int](
                        self.cleanup.take(), CleanupFailure[Int].failure(9)
                    ),
                )
            )
        )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "timeout source lost"))

    def settle_driver_loss(mut self) -> Self.E:
        if self.cleanup:
            return Self.E.finalization_failed(
                Finalization[Int](
                    PrimaryOutcome[Int].defected(
                        Defect(1, "timeout source lost")
                    ),
                    ReadyCleanup[Int](
                        self.cleanup.take(), CleanupFailure[Int].failure(9)
                    ),
                )
            )
        return self.driver_lost()


def source(unused: NoneType, mut env: Environment) -> Source:
    try:
        var cleanup = env.frames.reserve[CleanupRecord[Int]]()
        return Source(env.counts.try_clone(), cleanup^)
    except error:
        return Source(None, None)


def fast(value: Int, mut env: Environment) -> Outcome[Int, Int]:
    _ = env.counts._unsafe_mut_pointer()[].calls.fetch_add(1)
    return Outcome[Int, Int].success(value)


def expired() -> Int:
    return 77


def on_memory(error: MemoryError) -> Int:
    return -error.code


def failure(var outcome: Exit[Int, Int]) -> Int:
    try:
        _ = outcome^.take()
        return 0
    except reason:
        return classify[Policy](reason^, Policy())


def main() raises:
    var construction = PreparedMemory(32, 4096)
    var frames = PreparedMemory(32, 4096)
    var clock = PreparedClock(frames)
    var counts = frames.reserve[Counts]().initialize(Counts()).share()
    var env = Environment(
        frames.try_clone(), clock.try_clone(), counts.try_clone()
    )
    var recipe = Effect[Int, Int, Environment].pending_reason[
        NoneType, Source, source, on_memory
    ](None, construction)
    var timed = timeout[Int, Int, Environment, expired, on_memory](
        recipe^, Duration(2), construction
    )
    assert_equal(counts.value().calls.load(), 0)
    var state = _GraphState[Int, Int, Environment]()
    var context = RunContext()
    assert_false(Bool(state._unsafe_poll(timed, env, context)))
    assert_equal(clock.pending(), 1)
    var advance = clock.advance(frames, Duration(2))
    assert_false(advance.poll())
    assert_false(Bool(state._unsafe_poll(timed, env, context)))
    assert_equal(counts.value().signals.load(), 1)
    assert_false(Bool(state._unsafe_poll(timed, env, context)))
    counts._unsafe_mut_pointer()[].release.store(1)
    var terminal = state._unsafe_poll(timed, env, context)
    assert_true(Bool(terminal))
    assert_equal(failure(terminal.take()), 770009)
    assert_true(advance.poll())
    assert_equal(clock.pending(), 0)
    _ = advance^

    var immediate = Effect[Int, Int, Environment].leaf[Int, fast, on_memory](
        42, construction
    )
    var zero = timeout[Int, Int, Environment, expired, on_memory](
        immediate^, Duration(), construction
    )
    assert_equal(zero.run(env, Policy()).take(), 42)
    assert_equal(clock.pending(), 0)
    assert_equal(context.interrupted(), False)
    counts._unsafe_mut_pointer()[].release.store(0)
    counts._unsafe_mut_pointer()[].signals.store(0)
    var cancelled_source = Effect[Int, Int, Environment].pending_reason[
        NoneType, Source, source, on_memory
    ](None, construction)
    var cancelled_timeout = timeout[Int, Int, Environment, expired, on_memory](
        cancelled_source^, Duration(10), construction
    )
    var cancelled = _GraphState[Int, Int, Environment]()
    var cancellation = RunContext()
    assert_false(
        Bool(cancelled._unsafe_poll(cancelled_timeout, env, cancellation))
    )
    cancellation.request_cancel()
    cancelled._request_interrupt()
    assert_false(
        Bool(cancelled._unsafe_poll(cancelled_timeout, env, cancellation))
    )
    assert_equal(clock.pending(), 0)
    counts._unsafe_mut_pointer()[].release.store(1)
    var cancelled_exit = cancelled._unsafe_poll(
        cancelled_timeout, env, cancellation
    )
    assert_equal(failure(cancelled_exit.take()), -9991)
    _ = cancelled^

    counts._unsafe_mut_pointer()[].signals.store(0)
    var abandoned_source = Effect[Int, Int, Environment].pending_reason[
        NoneType, Source, source, on_memory
    ](None, construction)
    var abandoned_timeout = timeout[Int, Int, Environment, expired, on_memory](
        abandoned_source^, Duration(10), construction
    )
    var abandoned = _GraphState[Int, Int, Environment]()
    assert_false(Bool(abandoned._unsafe_poll(abandoned_timeout, env, context)))
    var loss = abandoned._unsafe_settle_driver_loss(abandoned_timeout, env)
    assert_equal(
        classify[Policy](loss.take(), Policy()),
        LibraryDefect.RunDriverDropped.code() * 10000 + 9,
    )
    assert_equal(clock.pending(), 0)
    _ = abandoned^

    var tiny_frames = PreparedMemory(4, 4096)
    var tiny_clock = PreparedClock(tiny_frames)
    var tiny_counts = tiny_frames.reserve[Counts]().initialize(Counts()).share()
    var tiny = Environment(
        tiny_frames.try_clone(), tiny_clock.try_clone(), tiny_counts.try_clone()
    )
    var cold = Effect[Int, Int, Environment].leaf[Int, fast, on_memory](
        99, construction
    )
    var refused = timeout[Int, Int, Environment, expired, on_memory](
        cold^, Duration(1), construction
    )
    var code = 0
    try:
        _ = refused.run(tiny, Policy()).take()
    except error:
        code = error
    assert_equal(code, -MemoryError.NoSlot)
    assert_equal(tiny_counts.value().calls.load(), 0)
    _ = tiny^
    _ = tiny_clock^
    _ = tiny_counts^
    assert_equal(tiny_frames.usage().active, 0)
    _ = state^
    _ = env^
    _ = counts^
    _ = clock^
    assert_equal(frames.usage().active, 0)
    print(
        "timeout: cold source, timer winner waits for cleanup, ordered failure"
        " retained, zero-delay source tie and retirement passed"
    )
