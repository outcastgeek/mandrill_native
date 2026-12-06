"""Pending writer serialization, immutable reads, rollback and settlement."""
from effect.concurrent.synchronized_ref import (
    SynchronizedRef,
    SynchronizedRefMemory,
    SynchronizedRefError,
    Snapshot,
)
from effect.concurrent.synchronized_effect import (
    HasSynchronizedRef,
    HasSynchronizedRefMemory,
    modify_synchronized_ref,
    read_synchronized_ref,
    make_synchronized_ref,
)
from effect.core.computation import Effect, Exit, _GraphState
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
    Defect,
    Refusal,
    ProviderFailure,
    Finalization,
    classify,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import PendingOperation, RunContext
from std.testing import assert_equal, assert_false, assert_true


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def interruption(self) -> Int:
        return -1

    def refusal(self, var reason: Refusal) -> Int:
        return -100 - reason.code

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -300

    def defect(self, var reason: Defect) -> Int:
        return -400

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -500


def identity(value: Int) -> Int:
    return value


def on_memory(error: MemoryError) -> Int:
    return -100 - error.code


def on_reference(error: SynchronizedRefError) -> Int:
    return -200 - error.code


struct Env(HasSynchronizedRef):
    comptime Value = Int
    var backing: PreparedMemory
    var cell: SynchronizedRef[Int]
    var updates: Int
    var seen: Int
    var fail: Bool

    def __init__(
        out self, var cell: SynchronizedRef[Int], fail: Bool = False
    ) raises MemoryError:
        self.backing = PreparedMemory(32, 4096)
        self.cell = cell^
        self.updates = 0
        self.seen = -1
        self.fail = fail

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing

    def synchronized_ref(ref self) -> ref[self] SynchronizedRef[Int]:
        return self.cell


@fieldwise_init
struct MakeEnv(HasSynchronizedRefMemory):
    comptime Value = Int
    var backing: PreparedMemory
    var cells: SynchronizedRefMemory[Int]
    var initializers: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing

    def synchronized_ref_memory(
        ref self,
    ) -> ref[self] SynchronizedRefMemory[Int]:
        return self.cells


def initial_value(mut env: MakeEnv) -> Outcome[Int, Int]:
    env.initializers += 1
    return Outcome[Int, Int].success(99)


@fieldwise_init
struct Delayed(PendingOperation):
    comptime A = Tuple[Int, Int]
    comptime E = FailureReason[Int]
    var remaining: Int
    var before: Int
    var fail: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Tuple[Int, Int], Int]]:
        # Accepted work acknowledges interruption only after both pending polls.
        if self.remaining > 0:
            self.remaining -= 1
            return None
        if context.interrupted():
            return Exit[Tuple[Int, Int], Int].failure(
                FailureReason[Int].interrupted()
            )
        if self.fail:
            return Exit[Tuple[Int, Int], Int].failure(
                FailureReason[Int].expected(91)
            )
        return Exit[Tuple[Int, Int], Int].success(
            (self.before, self.before + 1)
        )

    def cancelled(self) -> FailureReason[Int]:
        return FailureReason[Int].interrupted()

    def driver_lost(self) -> FailureReason[Int]:
        return FailureReason[Int].defected(Defect(-21, "driver lost"))


def delayed(capture: Tuple[Int, Bool], mut env: Env) -> Delayed:
    return Delayed(2, capture[0], capture[1])


def update(
    var snapshot: Snapshot[Int], mut env: Env
) -> Effect[Tuple[Int, Int], Int, Env]:
    env.updates += 1
    env.seen = snapshot.with_now(identity)
    return Effect[Tuple[Int, Int], Int, Env].pending_reason[
        Tuple[Int, Bool], Delayed, delayed, on_memory
    ]((env.seen, env.fail), env.backing)


def value(cell: SynchronizedRef[Int]) raises -> Int:
    return cell.read_now().with_now(identity)


def settled(var ready: Optional[Exit[Int, Int]]) raises -> Int:
    guard case .some(var terminal) = ready^ else:
        raise Error("expected terminal writer")
    try:
        return terminal^.take()
    except reason:
        raise Error("expected successful writer")


def failed(var ready: Optional[Exit[Int, Int]]) raises -> Int:
    guard case .some(var terminal) = ready^ else:
        raise Error("expected failed terminal writer")
    try:
        _ = terminal^.take()
    except reason:
        return classify[Errors](reason^, Errors())
    raise Error("expected writer failure")


def main() raises:
    var backing = PreparedMemory(32, 8192)
    var memory = SynchronizedRefMemory[Int].prepare(backing, 1, 4, 4)
    var reservation = memory.reserve()
    var cell = reservation^.initialize(10)
    var initial = cell.read_now()
    var construction = PreparedMemory(16, 4096)
    var program = modify_synchronized_ref[
        Env, Int, Int, update, on_reference, on_memory
    ](construction)
    var reading = read_synchronized_ref[Env, Int, on_memory](construction)
    var left_env = Env(cell.try_clone())
    var right_env = Env(cell.try_clone())
    var left = _GraphState[Int, Int, Env]()
    var right = _GraphState[Int, Int, Env]()
    var left_context = RunContext()
    var right_context = RunContext()
    assert_false(Bool(left._unsafe_poll(program, left_env, left_context)))
    assert_equal(left_env.updates, 1)
    assert_equal(left_env.seen, 10)
    assert_false(Bool(right._unsafe_poll(program, right_env, right_context)))
    assert_equal(right_env.updates, 0)
    assert_equal(value(cell), 10)

    var reader = _GraphState[Snapshot[Int], Int, Env]()
    var read_context = RunContext()
    var read_ready = reader._unsafe_poll(reading, right_env, read_context)
    assert_true(Bool(read_ready))
    var read_terminal = read_ready.take()
    var during: Snapshot[Int]
    try:
        during = read_terminal^.take()
    except reason:
        raise Error("expected reader success while writer is pending")
    assert_equal(during.with_now(identity), 10)
    assert_false(Bool(left._unsafe_poll(program, left_env, left_context)))
    assert_equal(value(cell), 10)
    assert_equal(
        settled(left._unsafe_poll(program, left_env, left_context)), 10
    )
    assert_equal(value(cell), 11)
    assert_equal(initial.with_now(identity), 10)
    assert_equal(during.with_now(identity), 10)
    assert_false(Bool(right._unsafe_poll(program, right_env, right_context)))
    assert_equal(right_env.updates, 1)
    assert_equal(right_env.seen, 11)
    assert_false(Bool(right._unsafe_poll(program, right_env, right_context)))
    assert_equal(
        settled(right._unsafe_poll(program, right_env, right_context)), 11
    )
    assert_equal(value(cell), 12)

    var failing_env = Env(cell.try_clone(), True)
    var failing = _GraphState[Int, Int, Env]()
    var failure_context = RunContext()
    assert_false(
        Bool(failing._unsafe_poll(program, failing_env, failure_context))
    )
    assert_false(
        Bool(failing._unsafe_poll(program, failing_env, failure_context))
    )
    assert_equal(
        failed(failing._unsafe_poll(program, failing_env, failure_context)), 91
    )
    assert_equal(value(cell), 12)

    var cancelled_env = Env(cell.try_clone())
    var following_env = Env(cell.try_clone())
    var cancelled = _GraphState[Int, Int, Env]()
    var following = _GraphState[Int, Int, Env]()
    var cancellation = RunContext()
    var following_context = RunContext()
    assert_false(
        Bool(cancelled._unsafe_poll(program, cancelled_env, cancellation))
    )
    assert_false(
        Bool(following._unsafe_poll(program, following_env, following_context))
    )
    cancellation.request_cancel()
    assert_false(
        Bool(cancelled._unsafe_poll(program, cancelled_env, cancellation))
    )
    assert_equal(value(cell), 12)
    assert_false(
        Bool(following._unsafe_poll(program, following_env, following_context))
    )
    assert_equal(following_env.updates, 0)
    var version_refusal = 0
    try:
        _ = cell.begin_write()
    except error:
        version_refusal = error.code
    assert_equal(version_refusal, SynchronizedRefError.memory_refused)
    assert_equal(
        failed(cancelled._unsafe_poll(program, cancelled_env, cancellation)), -1
    )
    assert_equal(value(cell), 12)
    # A candidate slot becomes reusable only after the child settles.
    var released_candidate = cell.begin_write()
    _ = released_candidate^
    assert_false(
        Bool(following._unsafe_poll(program, following_env, following_context))
    )
    assert_equal(following_env.updates, 1)
    assert_equal(following_env.seen, 12)
    assert_false(
        Bool(following._unsafe_poll(program, following_env, following_context))
    )
    assert_equal(
        settled(
            following._unsafe_poll(program, following_env, following_context)
        ),
        12,
    )
    assert_equal(value(cell), 13)
    assert_equal(initial.with_now(identity), 10)
    var one_version = SynchronizedRefMemory[Int].prepare(backing, 1, 1, 2)
    var one_reservation = one_version.reserve()
    var unchanged = one_reservation^.initialize(77)
    var refused_env = Env(unchanged.try_clone())
    var refused_writer = _GraphState[Int, Int, Env]()
    var refused_context = RunContext()
    assert_equal(
        failed(
            refused_writer._unsafe_poll(program, refused_env, refused_context)
        ),
        -200 - SynchronizedRefError.memory_refused,
    )
    assert_equal(refused_env.updates, 0)
    assert_equal(refused_env.seen, -1)
    assert_equal(value(unchanged), 77)

    var make_env = MakeEnv(PreparedMemory(16, 4096), one_version.try_clone(), 0)
    var making = make_synchronized_ref[
        MakeEnv, Int, initial_value, on_reference, on_memory
    ](construction)
    assert_equal(make_env.initializers, 0)
    var refused_make = making.run(make_env, Errors())
    assert_equal(
        refused_make.visit(
            lambda (created: SynchronizedRef[Int]) -> Int: 0,
            lambda (error: Int) -> Int: error,
        ),
        -200 - SynchronizedRefError.memory_refused,
    )
    assert_equal(make_env.initializers, 0)
    assert_equal(value(unchanged), 77)
    print(
        "synchronized updates: pending serialization, reads, rollback and"
        " interruption settlement"
    )
