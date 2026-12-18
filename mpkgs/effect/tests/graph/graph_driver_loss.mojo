from effect.core.computation import Effect, Exit, HasMemory, _GraphState
from effect.memory.storage import PreparedMemory, MemoryError, Reservation
from effect.core.outcome import (
    Outcome,
    FailureReason,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    PrimaryOutcome,
    CleanupFailure,
    CleanupRecord,
    ReadyCleanup,
    classify,
)
from effect.runtime.poll import RunContext, PendingOperation
from std.testing import assert_equal, assert_false, assert_true


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -50 - reason.cleanups.count()


@fieldwise_init
struct Capture(Movable):
    var settled: Pointer[Int, MutUnsafeUntrackedOrigin]
    var dropped: Pointer[Int, MutUnsafeUntrackedOrigin]


@fieldwise_init
struct Ordinary(PendingOperation):
    comptime A = Int
    comptime E = Int
    var settled: Pointer[Int, MutUnsafeUntrackedOrigin]
    var dropped: Pointer[Int, MutUnsafeUntrackedOrigin]

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        return None

    def cancelled(self) -> Int:
        return -20

    def driver_lost(self) -> Int:
        return -21

    def settle_driver_loss(mut self) -> Int:
        self.settled[] += 1
        return -21

    def __deinit__(deinit self):
        self.dropped[] += 1


@fieldwise_init
struct Structured(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var first: Optional[Reservation[CleanupRecord[Int]]]
    var second: Optional[Reservation[CleanupRecord[Int]]]
    var refusal: Optional[MemoryError]
    var settled: Pointer[Int, MutUnsafeUntrackedOrigin]
    var dropped: Pointer[Int, MutUnsafeUntrackedOrigin]

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Int, Int]]:
        if self.refusal:
            var error = self.refusal.take()
            return Exit[Int, Int].failure(
                FailureReason[Int].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        return None

    def cancelled(self) -> FailureReason[Int]:
        return FailureReason[Int].interrupted()

    def driver_lost(self) -> FailureReason[Int]:
        return FailureReason[Int].defected(Defect(1, "lost"))

    def settle_driver_loss(mut self) -> FailureReason[Int]:
        self.settled[] += 1
        if not self.first or not self.second:
            return self.driver_lost()
        var first = self.first.take()
        var second = self.second.take()
        var report = Finalization[Int](
            PrimaryOutcome[Int].defected(Defect(1, "lost")),
            ReadyCleanup[Int](first^, CleanupFailure[Int].failure(17)),
        )
        report.append_cleanup(
            ReadyCleanup[Int](second^, CleanupFailure[Int].failure(19))
        )
        return FailureReason[Int].finalization_failed(report^)

    def __deinit__(deinit self):
        self.dropped[] += 1


def ordinary(capture: Capture, mut env: Env) -> Ordinary:
    return Ordinary(capture.settled, capture.dropped)


def structured(capture: Capture, mut env: Env) -> Structured:
    var first: Optional[Reservation[CleanupRecord[Int]]] = None
    var second: Optional[Reservation[CleanupRecord[Int]]] = None
    var refusal: Optional[MemoryError] = None
    try:
        first = env.storage.reserve[CleanupRecord[Int]]()
        second = env.storage.reserve[CleanupRecord[Int]]()
    except error:
        refusal = error^
    return Structured(
        first^, second^, refusal^, capture.settled, capture.dropped
    )


def recover(var error: Int) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(99)


def refusal(error: MemoryError) -> Int:
    return -error.code


def pointer(mut value: Int) -> Pointer[Int, MutUnsafeUntrackedOrigin]:
    return Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=value))
    )


def main() raises:
    var storage = PreparedMemory(12, 1024)
    var env = Env(PreparedMemory(4, 1024))
    var settled = 0
    var dropped = 0
    var recipe = Effect[Int, Int, Env].unsafe_pending[
        Capture, Ordinary, ordinary, refusal
    ](Capture(pointer(settled), pointer(dropped)), storage)
    var recovery = recipe^.recover[recover, refusal](storage)
    var state = _GraphState[Int, Int, Env]()
    var context = RunContext()
    assert_false(Bool(state._unsafe_poll(recovery, env, context)))
    var reason = state._unsafe_settle_driver_loss(recovery, env)
    assert_true(Bool(reason))
    var raw = reason.take()
    assert_equal(classify[Policy](raw^, Policy()), -40)
    assert_equal(settled, 1)
    assert_equal(dropped, 1)
    assert_equal(env.storage.usage().active, 0)
    var structured_recipe = Effect[Int, Int, Env].unsafe_pending_reason[
        Capture, Structured, structured, refusal
    ](Capture(pointer(settled), pointer(dropped)), storage)
    var structured_recovery = structured_recipe^.recover[recover, refusal](
        storage
    )
    var second = _GraphState[Int, Int, Env]()
    assert_false(Bool(second._unsafe_poll(structured_recovery, env, context)))
    assert_equal(env.storage.usage().active, 4)
    var refused = False
    try:
        _ = env.storage.reserve[Int]()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    var complete = second._unsafe_settle_driver_loss(structured_recovery, env)
    assert_true(Bool(complete))
    var retained = complete.take()
    assert_equal(retained.cleanup_count(), 2)
    assert_equal(classify[Policy](retained^, Policy()), -52)
    assert_equal(settled, 2)
    assert_equal(dropped, 2)
    assert_equal(env.storage.usage().active, 0)
    print(
        "graph driver loss: settles before drop, ordinary defect bypasses"
        " recovery, complete cleanup retained"
    )
