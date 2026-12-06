"""Fresh bounded iterables and one accepted mapped Effect per item."""
from std.atomic import Atomic
from std.collections import Array
from std.testing import assert_equal, assert_false, assert_true
from runtime import Policy, on_memory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, HasMemory, Exit, _GraphState
from effect.core.outcome import Outcome, FailureReason, Refusal
from effect.memory.storage import PreparedMemory, SharedSlot, SlotLease
from effect.runtime.poll import PendingOperation, RunContext
from effect.stream.iterable import from_iterable, PreparedIterator
from effect.memory.buffer import PreparedValues
from effect.stream.pull import StreamBatch
from effect.stream.stream_transform import MappedValue


@fieldwise_init
struct Env(HasMemory, UnsafeAuditedCapture):
    var frames: PreparedMemory
    var stages: PreparedMemory
    var recipes: PreparedMemory
    var payloads: PreparedMemory
    var seen: SharedSlot[Atomic[Int64]]

    @staticmethod
    def audit_capture():
        # Fixed fixture Atomic[Int64] owns only its native scalar, no pointees.
        require_owned_capture[PreparedMemory]()

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def retain(mut env: Env) -> Exit[Env, Int]:
    try:
        return Exit[Env, Int].success(
            Env(
                env.frames.try_clone(),
                env.stages.try_clone(),
                env.recipes.try_clone(),
                env.payloads.try_clone(),
                env.seen.try_clone(),
            )
        )
    except error:
        return Exit[Env, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


def select(mut env: Env) -> Exit[PreparedMemory, Int]:
    try:
        return Exit[PreparedMemory, Int].success(env.stages.try_clone())
    except error:
        return Exit[PreparedMemory, Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


def items(input: Int, mut env: Env) -> Exit[Array[SlotLease[Int], 2], Int]:
    try:
        var first = env.payloads.reserve[Int]().initialize(input)
        var second = env.payloads.reserve[Int]().initialize(input + 1)
        return Exit[Array[SlotLease[Int], 2], Int].success([first^, second^])
    except error:
        return Exit[Array[SlotLease[Int], 2], Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


@fieldwise_init
struct Pending(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var value: Int
    var polled: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, FailureReason[Int]]]:
        if not self.polled:
            self.polled = True
            return None
        if context.interrupted():
            return Outcome[Int, FailureReason[Int]].failure(
                FailureReason[Int].interrupted()
            )
        return Outcome[Int, FailureReason[Int]].success(self.value)

    def cancelled(self) -> FailureReason[Int]:
        return FailureReason[Int].interrupted()

    def driver_lost(self) -> FailureReason[Int]:
        return FailureReason[Int].interrupted()


def operation(value: SlotLease[Int], mut env: Env) -> Pending:
    _ = env.seen._unsafe_mut_pointer()[].fetch_add(1)
    return Pending(value.value() * 2, False)


def transform(var value: SlotLease[Int], mut env: Env) -> Effect[Int, Int, Env]:
    return Effect[Int, Int, Env].pending_reason[
        SlotLease[Int], Pending, operation, on_memory
    ](value^, env.recipes)


def consume_action(
    value: SlotLease[Int], mut env: Env
) -> Outcome[NoneType, Int]:
    _ = env.seen._unsafe_mut_pointer()[].fetch_add(Int64(value.value()))
    return Outcome[NoneType, Int].success(None)


def consume(
    var value: SlotLease[Int], mut env: Env
) -> Effect[NoneType, Int, Env]:
    return Effect[NoneType, Int, Env].leaf[
        SlotLease[Int], consume_action, on_memory
    ](value^, env.recipes)


def dynamic_items(
    count: Int, mut env: Env
) -> Exit[PreparedIterator[SlotLease[Int]], Int]:
    try:
        var values = PreparedValues[SlotLease[Int]](env.frames, count)
        for index in range(count):
            values.append(env.payloads.reserve[Int]().initialize(40 + index))
        return Exit[PreparedIterator[SlotLease[Int]], Int].success(
            PreparedIterator(values^)
        )
    except error:
        return Exit[PreparedIterator[SlotLease[Int]], Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


def runtime_output(mut env: Env) -> Exit[PreparedValues[SlotLease[Int]], Int]:
    try:
        return Exit[PreparedValues[SlotLease[Int]], Int].success(
            PreparedValues[SlotLease[Int]](env.stages, 2)
        )
    except error:
        return Exit[PreparedValues[SlotLease[Int]], Int].failure(
            FailureReason[Int].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


def inspect(value: MappedValue[Int]) -> Int:
    return value.with_value(lambda (item: Int) -> Int: item)


def main() raises:
    var controls = PreparedMemory(1, 512)
    var seen = (
        controls.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var env = Env(
        PreparedMemory(32, 4096),
        PreparedMemory(4, 512),
        PreparedMemory(8, 1024),
        PreparedMemory(2, 512),
        seen.try_clone(),
    )
    var construction = PreparedMemory(4, 4096)
    var source = from_iterable[Int, SlotLease[Int], Int, Env, 2, items]()
    var mapped = source.map_effect[Int, Env, transform, retain, select]()
    var program = mapped.collect[2, on_memory](10, construction)
    assert_equal(seen.value().load(), 0)
    for _ in range(2):
        var output = program.run(env, Policy()).take()
        assert_equal(output.with_item(0, inspect).or_else(-1), 20)
        assert_equal(output.with_item(1, inspect).or_else(-1), 22)
        assert_equal(env.payloads.usage().active, 0)
        assert_equal(env.stages.usage().active, 2)
        _ = output^
        assert_equal(env.stages.usage().active, 0)
        assert_equal(env.frames.usage().active, 0)
        assert_equal(env.recipes.usage().active, 0)
    assert_equal(seen.value().load(), 4)
    var state = _GraphState[StreamBatch[MappedValue[Int], 2], Int, Env]()
    var context = RunContext()
    assert_false(state._unsafe_poll(program, env, context))
    assert_equal(env.payloads.usage().active, 2)
    context.request_cancel()
    state._request_interrupt()
    var cancelled = state._unsafe_poll(program, env, context)
    var terminal = cancelled.take()
    assert_true(terminal.is_failure())
    try:
        _ = terminal^.take()
    except reason:
        assert_true(reason.is_interrupted())
    assert_equal(env.payloads.usage().active, 0)
    assert_equal(env.stages.usage().active, 0)
    assert_equal(env.frames.usage().active, 0)
    assert_equal(env.recipes.usage().active, 0)
    seen._unsafe_mut_pointer()[].store(0)
    var consumer_storage = PreparedMemory(4, 4096)
    var consumer = source.run_for_each[Env, consume, retain, select, on_memory](
        10, consumer_storage
    )
    assert_equal(seen.value().load(), 0)
    _ = consumer.run(env, Policy()).take()
    assert_equal(seen.value().load(), 21)
    assert_equal(env.payloads.usage().active, 0)
    assert_equal(env.stages.usage().active, 0)
    assert_equal(env.frames.usage().active, 0)
    assert_equal(env.recipes.usage().active, 0)
    var dynamic_storage = PreparedMemory(2, 4096)
    var dynamic = from_iterable[
        Int, PreparedIterator[SlotLease[Int]], Int, Env, dynamic_items
    ]()
    var dynamic_program = dynamic.collect[2, on_memory](2, dynamic_storage)
    var dynamic_output = dynamic_program.run(env, Policy()).take()
    assert_equal(
        dynamic_output.with_item(
            0, lambda (item: SlotLease[Int]) -> Int: item.value()
        ).or_else(-1),
        40,
    )
    assert_equal(
        dynamic_output.with_item(
            1, lambda (item: SlotLease[Int]) -> Int: item.value()
        ).or_else(-1),
        41,
    )
    assert_equal(env.frames.usage().active, 1)
    assert_equal(env.payloads.usage().active, 2)
    _ = dynamic_output^
    assert_equal(env.frames.usage().active, 0)
    assert_equal(env.payloads.usage().active, 0)
    var runtime_storage = PreparedMemory(2, 4096)
    var runtime_program = dynamic.collect_prepared[runtime_output, on_memory](
        2, runtime_storage
    )
    var runtime_values = runtime_program.run(env, Policy()).take()
    assert_equal(
        runtime_values.with_value(
            lambda (values: PreparedValues[SlotLease[Int]]) -> Int: len(values)
        ),
        2,
    )
    assert_equal(env.payloads.usage().active, 2)
    _ = runtime_values^
    assert_equal(env.payloads.usage().active, 0)
    assert_equal(env.stages.usage().active, 0)
    assert_equal(env.frames.usage().active, 0)
    print(
        "stream iterable/map_effect/run_for_each: reusable move-only input,"
        " pending cancellation, dynamic iterator, R ownership: PASS"
    )
