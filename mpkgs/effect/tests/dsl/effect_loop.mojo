"""Effectful guarded loops retire pending bodies before their next iteration."""
from effect import (
    Defect,
    Effect,
    Exit,
    FailureReason,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    Refusal,
    SlotLease,
    Finalization,
    ProviderFailure,
    ensuring,
    loop,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import _GraphState
from effect.runtime.poll import PendingOperation, RunContext
from std.testing import assert_equal, assert_true

comptime State = SlotLease[Int]


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory
    var limit: Int
    var fail_at: Int
    var cancel_at: Int
    var cleanup_fail_at: Int
    var calls: Int
    var closed: Int
    var peak: Int
    var ordered: Bool

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def on_memory(error: MemoryError) -> Int:
    return -error.code


def keep_going(state: State, env: Environment) -> Bool:
    return state.value() < env.limit


@fieldwise_init
struct Waiting(PendingOperation, UnsafeAuditedCapture):
    comptime A = State
    comptime E = FailureReason[Int]
    var next: Optional[State]
    var failure: Optional[FailureReason[Int]]
    var cancel: Bool
    var pending: Bool

    @staticmethod
    def audit_capture():
        # Both optional arms own their payload. No application pointers or
        # borrowed environments are retained by this operation.
        require_owned_capture[State]()
        require_owned_capture[FailureReason[Int]]()

    def poll(mut self, mut context: RunContext) -> Optional[Exit[State, Int]]:
        if self.pending:
            self.pending = False
            if self.cancel:
                context.request_cancel()
            return None
        if context.interrupted():
            self.next = None
            return Exit[State, Int].failure(self.cancelled())
        if self.failure:
            self.next = None
            return Exit[State, Int].failure(self.failure.take())
        return Exit[State, Int].success(self.next.take())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "test iteration lost"))


def start_wait(state: State, mut env: Environment) -> Waiting:
    var next: Optional[State] = None
    var failure: Optional[FailureReason[Int]] = None
    if state.value() == env.fail_at:
        failure = FailureReason[Int].expected(13)
    else:
        try:
            next = env.memory().reserve[Int]().initialize(state.value() + 1)
        except error:
            failure = FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
    return Waiting(next^, failure^, state.value() == env.cancel_at, True)


def close(stage: Int, mut env: Environment) -> Outcome[NoneType, Int]:
    env.closed += 1
    if stage == env.cleanup_fail_at:
        return Outcome[NoneType, Int].failure(17)
    return Outcome[NoneType, Int].success(None)


def step(
    var state: State, mut env: Environment
) -> Effect[State, Int, Environment]:
    # No new iteration begins while the previous body's cleanup is outstanding.
    env.ordered = env.ordered and env.closed == env.calls
    env.calls += 1
    env.peak = max(env.peak, env.storage.usage().active)
    var stage = state.value()
    var work = Effect[State, Int, Environment].pending_reason[
        State, Waiting, start_wait, on_memory
    ](state^, env.memory())
    var cleanup = Effect[NoneType, Int, Environment].leaf[
        Int, close, on_memory
    ](stage, env.memory())
    return ensuring[on_memory=on_memory](work^, cleanup^, env.memory())


def exercise(
    limit: Int,
    fail_at: Int = -1,
    cancel_at: Int = -1,
    cleanup_fail_at: Int = -1,
) raises:
    var construction = PreparedMemory(12, 4096)
    var frames = PreparedMemory(32, 4096)
    var initial = frames.reserve[Int]().initialize(0)
    var env = Environment(
        frames^, limit, fail_at, cancel_at, cleanup_fail_at, 0, 0, 0, True
    )
    comptime description = loop[condition=keep_going, body=step]()
    var recipe = description.bind_input_once[on_memory](initial^, construction)
    assert_equal(env.calls, 0)
    var cursor = _GraphState[State, Int, Environment]()
    var context = RunContext()
    var ready: Optional[Exit[State, Int]] = None
    var polls = 0
    while not ready and polls < 100000:
        ready = cursor._unsafe_poll(recipe, env, context)
        polls += 1
    assert_true(Bool(ready))
    assert_true(polls > env.calls)
    _ = cursor^
    _ = recipe^
    assert_equal(env.closed, env.calls)
    assert_true(env.peak < 16)
    assert_true(env.ordered)
    if fail_at >= 0 or cancel_at >= 0 or cleanup_fail_at >= 0:
        var expected = False
        var interrupted = False
        var finalized = False
        try:
            _ = ready.take().take()
        except reason:
            expected = reason.is_expected()
            interrupted = reason._primary_is_interrupted()
            finalized = reason.visit[Bool](
                lambda (error: Int) -> Bool: False,
                lambda (error: Refusal) -> Bool: False,
                lambda () -> Bool: False,
                lambda (error: ProviderFailure) -> Bool: False,
                lambda (error: Defect) -> Bool: False,
                lambda (error: Finalization[Int]) -> Bool: True,
            )
        assert_equal(expected, fail_at >= 0)
        assert_equal(interrupted, cancel_at >= 0)
        assert_equal(finalized, cleanup_fail_at >= 0)
        assert_equal(env.calls, 1 if cleanup_fail_at >= 0 else 3)
    else:
        var final_state: State
        try:
            final_state = ready.take().take()
        except reason:
            print(
                "loop failure",
                reason.visit[Int](
                    lambda (error: Int) -> Int: error,
                    lambda (error: Refusal) -> Int: 1000 + error.code,
                    lambda () -> Int: 2000,
                    lambda (error: ProviderFailure) -> Int: 3000 + error.code,
                    lambda (error: Defect) -> Int: 4000 + error.code,
                    lambda (error: Finalization[Int]) -> Int: 5000,
                ),
                "calls",
                env.calls,
                "closed",
                env.closed,
                "peak",
                env.peak,
            )
            raise Error("unexpected loop failure")
        assert_equal(final_state.value(), limit)
        assert_equal(env.calls, limit)
        # The physically admitted payload outlives every graph and recipe.
        assert_equal(env.storage.usage().active, 1)
        _ = final_state^
    assert_equal(env.storage.usage().active, 0)
    assert_equal(construction.usage().active, 0)


def stopped_before_start(cancelled: Bool) raises:
    var construction = PreparedMemory(12, 4096)
    var frames = PreparedMemory(32 if cancelled else 2, 4096)
    var initial = frames.reserve[Int]().initialize(0)
    var env = Environment(frames^, 3, -1, -1, -1, 0, 0, 0, True)
    comptime description = loop[condition=keep_going, body=step]()
    var recipe = description.bind_input_once[on_memory](initial^, construction)
    var cursor = _GraphState[State, Int, Environment]()
    var context = RunContext()
    if cancelled:
        context.request_cancel()
    var ready = cursor._unsafe_poll(recipe, env, context)
    assert_true(Bool(ready))
    var code = 0
    try:
        _ = ready.take().take()
    except reason:
        code = reason.visit[Int](
            lambda (error: Int) -> Int: error,
            lambda (error: Refusal) -> Int: -error.code,
            lambda () -> Int: -100,
            lambda (error: ProviderFailure) -> Int: -200,
            lambda (error: Defect) -> Int: -300,
            lambda (error: Finalization[Int]) -> Int: -400,
        )
    assert_equal(code, -100 if cancelled else -MemoryError.NoSlot)
    assert_equal(env.calls, 0)
    assert_equal(env.closed, 0)
    _ = cursor^
    _ = recipe^
    assert_equal(env.storage.usage().active, 0)


def driver_loss() raises:
    var construction = PreparedMemory(12, 4096)
    var frames = PreparedMemory(32, 4096)
    var initial = frames.reserve[Int]().initialize(0)
    var env = Environment(frames^, 3, -1, -1, -1, 0, 0, 0, True)
    comptime description = loop[condition=keep_going, body=step]()
    var recipe = description.bind_input_once[on_memory](initial^, construction)
    var cursor = _GraphState[State, Int, Environment]()
    var context = RunContext()
    for _ in range(10):
        _ = cursor._unsafe_poll(recipe, env, context)
        if env.calls == 1:
            break
    # The factory has selected the next graph; this poll starts its body.
    _ = cursor._unsafe_poll(recipe, env, context)
    assert_equal(env.calls, 1)
    assert_equal(env.closed, 0)
    var settled = cursor._unsafe_settle_driver_loss(recipe, env)
    assert_true(Bool(settled))
    assert_equal(
        settled.value().visit[Int](
            lambda (error: Int) -> Int: 0,
            lambda (error: Refusal) -> Int: 0,
            lambda () -> Int: 0,
            lambda (error: ProviderFailure) -> Int: 0,
            lambda (error: Defect) -> Int: error.code,
            lambda (error: Finalization[Int]) -> Int: 0,
        ),
        1,
    )
    assert_equal(env.closed, 1)
    _ = settled^
    _ = cursor^
    _ = recipe^
    assert_equal(env.storage.usage().active, 0)


def main() raises:
    exercise(10000)
    exercise(10, fail_at=2)
    exercise(10, cancel_at=2)
    exercise(10, cleanup_fail_at=0)
    stopped_before_start(False)
    stopped_before_start(True)
    driver_loss()
    print(
        "effectful DSL loop: bounded cursor, owned payload, pending, failure"
        " and cleanup: PASS"
    )
