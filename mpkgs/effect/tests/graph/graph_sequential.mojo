from effect.core.computation import Effect, HasMemory, Exit
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.testing import assert_equal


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
        return -50


from effect.core.computation import _GraphState
from effect.runtime.poll import PendingOperation, RunContext
from effect.memory.storage import SharedSlot


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory
    var order: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def refusal(error: MemoryError) -> Int:
    return -error.code


def body(var value: Int, mut env: Env) -> Effect[Int, Int, Env]:
    env.order = env.order * 10 + value
    return Effect[Int, Int, Env].succeed[on_memory=refusal](
        value + 1, env.memory()
    )


@fieldwise_init
struct Pending(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var value: Int
    var suspended: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, FailureReason[Int]]]:
        if context.interrupted():
            return Outcome[Int, FailureReason[Int]].failure(
                FailureReason[Int].interrupted()
            )
        if not self.suspended:
            self.suspended = True
            return None
        return Outcome[Int, FailureReason[Int]].success(self.value)

    def cancelled(self) -> FailureReason[Int]:
        return FailureReason[Int].interrupted()

    def driver_lost(self) -> FailureReason[Int]:
        return FailureReason[Int].defected(Defect(1, "lost"))


def pending(value: Int, mut env: Env) -> Pending:
    env.order = env.order * 10 + value
    return Pending(value, False)


@fieldwise_init
struct Owned(Movable):
    var value: Int
    var drops: SharedSlot[Int]

    def __deinit__(deinit self):
        # SAFETY: this single-thread fixture retains the counter owner.
        self.drops._unsafe_mut_pointer()[] += 1


def main() raises:
    var storage = PreparedMemory(256, 4096)
    var env = Env(PreparedMemory(128, 4096), 0)
    var first = Effect[Int, Int, Env].succeed[on_memory=refusal](1, storage)
    var second = Effect[Int, Int, Env].succeed[on_memory=refusal](2, storage)
    var pair = first^.zip[Int, refusal](second^, storage)
    for _ in range(2):
        var result = pair.run(env, Policy()).take()
        assert_equal(result[0], 1)
        assert_equal(result[1], 2)
    var a = Effect[Int, Int, Env].succeed[on_memory=refusal](3, storage)
    var b = Effect[Int, Int, Env].succeed[on_memory=refusal](4, storage)
    var all = Effect[Int, Int, Env].all[on_memory=refusal]([a^, b^], storage)
    for _ in range(2):
        var values = all.run(env, Policy()).take()
        assert_equal(values[0], 3)
        assert_equal(values[1], 4)
    var traversal = Effect[Int, Int, Env].for_each[
        body=body, on_memory=refusal
    ]([5, 6], storage)
    assert_equal(env.order, 0)
    var traversed = traversal.run(env, Policy()).take()
    assert_equal(traversed[0], 6)
    assert_equal(traversed[1], 7)
    assert_equal(env.order, 56)
    env.order = 0
    var failed = Effect[Int, Int, Env].fail[on_memory=refusal](77, storage)
    var skipped = Effect[Int, Int, Env].pending_reason[
        Int, Pending, pending, refusal
    ](2, storage)
    var failure = failed^.zip[Int, refusal](skipped^, storage)
    var code = 0
    try:
        _ = failure.run(env, Policy()).take()
    except error:
        code = error
    assert_equal(code, 77)
    assert_equal(env.order, 0)
    var counters = PreparedMemory(1, 512)
    var drops = counters.reserve[Int]().initialize(0).share()
    var left = Effect[Owned, Int, Env].from_result_once[refusal](
        Outcome[Owned, Int].success(Owned(41, drops.try_clone())), storage
    )
    var right = Effect[Int, Int, Env].pending_reason[
        Int, Pending, pending, refusal
    ](2, storage)
    var suspended = left^.zip[Int, refusal](right^, storage)
    var state = _GraphState[Tuple[Owned, Int], Int, Env]()
    var context = RunContext()
    assert_equal(Bool(state._unsafe_poll(suspended, env, context)), False)
    assert_equal(env.order, 2)
    assert_equal(drops.value(), 0)
    context.request_cancel()
    var terminal_poll = state._unsafe_poll(suspended, env, context)
    var terminal = terminal_poll.take()
    try:
        _ = terminal^.take()
    except reason:
        assert_equal(reason.is_interrupted(), True)
    assert_equal(drops.value(), 1)
    assert_equal(env.storage.usage().active, 0)
    env.order = 0
    var one = Effect[Int, Int, Env].pending_reason[
        Int, Pending, pending, refusal
    ](1, storage)
    var two = Effect[Int, Int, Env].pending_reason[
        Int, Pending, pending, refusal
    ](2, storage)
    var pending_all = Effect[Int, Int, Env].all[on_memory=refusal](
        [one^, two^], storage
    )
    var collecting = _GraphState[Array[Int, 2], Int, Env]()
    var ready_context = RunContext()
    assert_equal(
        Bool(collecting._unsafe_poll(pending_all, env, ready_context)), False
    )
    assert_equal(env.order, 1)
    assert_equal(
        Bool(collecting._unsafe_poll(pending_all, env, ready_context)), False
    )
    assert_equal(env.order, 12)
    var ready_poll = collecting._unsafe_poll(pending_all, env, ready_context)
    var ready = ready_poll.take()
    var values: Array[Int, 2]
    try:
        values = ready^.take()
    except reason:
        raise Error("sequential collection failed")
    assert_equal(values[0], 1)
    assert_equal(values[1], 2)
    assert_equal(env.storage.usage().active, 0)
    var owned_one = Effect[Owned, Int, Env].from_result_once[refusal](
        Outcome[Owned, Int].success(Owned(51, drops.try_clone())), storage
    )
    var owned_two = Effect[Owned, Int, Env].from_result_once[refusal](
        Outcome[Owned, Int].success(Owned(52, drops.try_clone())), storage
    )
    var owned_all = Effect[Owned, Int, Env].all[on_memory=refusal](
        [owned_one^, owned_two^], storage
    )
    var owned_values = owned_all.run(env, Policy()).take()
    assert_equal(owned_values[0].value, 51)
    assert_equal(owned_values[1].value, 52)
    assert_equal(drops.value(), 1)
    _ = owned_values^
    assert_equal(drops.value(), 3)
    env.order = 0
    var empty = Effect[Int, Int, Env].for_each[body=body, on_memory=refusal](
        Array[Int, 0](), storage
    )
    var empty_values = empty.run(env, Policy()).take()
    assert_equal(len(empty_values), 0)
    assert_equal(env.order, 0)
    for cells in range(1, 20):
        var bounded = Env(PreparedMemory(cells, 4096), 0)
        try:
            _ = pair.run(bounded, Policy()).take()
        except error:
            assert_equal(error, -MemoryError.NoSlot)
        assert_equal(bounded.storage.usage().active, 0)
    var tiny = Env(PreparedMemory(1, 4096), 0)
    try:
        _ = pair.run(tiny, Policy()).take()
    except error:
        code = error
    assert_equal(code, -MemoryError.NoSlot)
    assert_equal(tiny.order, 0)
    assert_equal(tiny.storage.usage().active, 0)
    print(
        "sequential: reusable zip/all/traversal, ordered suspension,"
        " cancellation, refusal passed"
    )
