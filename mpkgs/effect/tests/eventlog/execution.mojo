"""Typed ordinary execution instantiates the real inspect/handler/append path."""
from effect.eventlog.event_log import (
    EventLog,
    EventInvocation,
    EventRunOutcome,
    EventRunError,
    EventCommitPolicy,
)
from effect.eventlog.event_builder import EventDefinition
from effect.core.computation import Effect, EffectConstruction
from effect.core.outcome import Outcome
from effect.memory.storage import SharedSlot, MemoryError
from journal import Env
from event_builder import Value
from effect.eventlog.types import JournalError


@fieldwise_init
struct Handler(
    Movable,
    def(
        var SharedSlot[Value[0]],
    ) -> Effect[Outcome[Value[1], Value[2]], Int, Env],
):
    var construction: EffectConstruction[Int, Env]

    def __call__(
        self, var payload: SharedSlot[Value[0]]
    ) -> Effect[Outcome[Value[1], Value[2]], Int, Env]:
        return .from_result_once_with_storage(
            self.construction,
            .success(
                Outcome[Value[1], Value[2]].success(
                    Value[1](payload.value().number + 1)
                )
            ),
        )


@export
def execute(
    construction: EffectConstruction[EventRunError[JournalError, Int], Env],
    var handler_construction: EffectConstruction[Int, Env],
    var definition: EventDefinition[Value[0], Value[1], Value[2]],
    var invocation: EventInvocation[Value[0]],
) -> Effect[
    EventRunOutcome[Value[1], Value[2]], EventRunError[JournalError, Int], Env
]:
    return (
        EventLog[Value[0], Value[1], Value[2]]
        .new(definition^, EventCommitPolicy.success_only())
        .execute[Int, Env, Handler](
            construction, invocation^, Handler(handler_construction^)
        )
    )


def main() raises:
    ordinary_cycle()


from effect.eventlog.handled_event import (
    HandledEvent,
    AggregateEvent,
    EventHandlerContext,
)
from effect.eventlog.declarations import handled_event_with_context
from effect.eventlog.types import (
    EventJournalId,
    AggregateId,
    EventId,
    JournalCursor,
)
from effect.data.primary_key import KeyNamespace, StableKey
from effect.time.duration import UtcMillis
from effect.memory.storage import PreparedMemory
from event_builder import make_definition, Keys
from journal import Authority, Journal
from std.testing import assert_equal, assert_true
from std.atomic import Atomic


@fieldwise_init
struct Select(Movable, def(Value[0]) raises MemoryError -> AggregateId):
    var aggregate: AggregateId

    def __call__(self, value: Value[0]) raises MemoryError -> AggregateId:
        return self.aggregate.try_clone()


@fieldwise_init
struct ContextHandler(
    Movable,
    def(
        var EventHandlerContext, var SharedSlot[Value[0]]
    ) -> Effect[Outcome[Value[1], Value[2]], Int, Env],
):
    var construction: EffectConstruction[Int, Env]
    var calls: SharedSlot[Atomic[Int]]

    def __call__(
        self,
        var context: EventHandlerContext,
        var payload: SharedSlot[Value[0]],
    ) -> Effect[Outcome[Value[1], Value[2]], Int, Env]:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(1)
        if context.expected.value() != 0:
            return .from_result_once_with_storage(
                self.construction, .failure(99)
            )
        return .from_result_once_with_storage(
            self.construction,
            .success(
                Outcome[Value[1], Value[2]].success(
                    Value[1](payload.value().number + 1)
                )
            ),
        )


def handler_memory(error: MemoryError) -> Int:
    return error.code


def capacity(error: MemoryError) -> EventRunError[JournalError, Int]:
    return .journal(JournalError.memory(error))


def ordinary_cycle() raises:
    var memory = PreparedMemory(2048, 65536)
    var retention = Authority.prepare(memory)
    var journal = Journal.prepare(memory, retention^)
    var env = Env(memory.try_clone(), journal^)
    var namespace = KeyNamespace[Keys]("ordinary-events", memory)
    var key = StableKey[Keys].new(namespace, UInt64(1), memory)
    var journal_id = EventJournalId.from_stable(key.try_clone())
    var aggregate = AggregateId.from_stable(key.try_clone())
    var event = EventId.from_stable(key^)
    var construction = EffectConstruction[
        EventRunError[JournalError, Int], Env
    ](memory.try_clone(), capacity)
    var body = EffectConstruction[Int, Env](memory.try_clone(), handler_memory)
    var payload = memory.reserve[Value[0]]().initialize(Value[0](3)).share()
    var bound = AggregateEvent[Value[0], Value[1], Value[2]].new(
        make_definition(memory), Select(aggregate.try_clone()), memory
    )
    var calls = memory.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    var handled = handled_event_with_context[
        Value[0], Value[1], Value[2], Int, Env, ContextHandler
    ](bound^, .success_only(), ContextHandler(body^, calls.try_clone()), memory)
    assert_true(handled.group() == handled.definition().group())
    assert_true(handled.tag() == handled.definition().tag())
    var operation = handled.execute(
        construction,
        journal_id.try_clone(),
        event.try_clone(),
        JournalCursor(0),
        UtcMillis(5),
        payload.try_clone(),
    )
    assert_equal(calls.value().load(), 0)
    var exit = operation._unsafe_run_exit(env)
    var result: EventRunOutcome[Value[1], Value[2]]
    try:
        result = exit^.take()
    except:
        raise Error("ordinary commit")
    assert_true(result.is_committed())
    var parts: Tuple[Outcome[Value[1], Value[2]], JournalCursor]
    try:
        parts = result^.take_committed()
    except:
        raise Error("committed result")
    var outcome, cursor = parts^
    assert_equal(cursor.value(), UInt64(1))
    var value: Value[1]
    try:
        value = outcome^.take()
    except:
        raise Error("domain")
    assert_equal(value.number, 4)
    assert_equal(calls.value().load(), 1)
    # Re-evaluating the same cold recipe repeats inspection, not the handler.
    var replay_exit = operation._unsafe_run_exit(env)
    var duplicate: EventRunOutcome[Value[1], Value[2]]
    try:
        duplicate = replay_exit^.take()
    except:
        raise Error("ordinary duplicate")
    assert_true(duplicate.is_duplicate())
    assert_equal(calls.value().load(), 1)


@export
def payload_only_factory(
    var definition: EventDefinition[Value[0], Value[1], Value[2]],
    var aggregate: AggregateId,
    var construction: EffectConstruction[Int, Env],
    memory: PreparedMemory,
) raises MemoryError -> HandledEvent[Value[0], Value[1], Value[2], Int, Env]:
    return HandledEvent[Value[0], Value[1], Value[2], Int, Env].new(
        definition^,
        Select(aggregate^),
        .success_only(),
        Handler(construction^),
        memory,
    )


@export
def bound_payload_factory(
    var bound: AggregateEvent[Value[0], Value[1], Value[2]],
    var construction: EffectConstruction[Int, Env],
    memory: PreparedMemory,
) raises MemoryError -> HandledEvent[Value[0], Value[1], Value[2], Int, Env]:
    return HandledEvent[Value[0], Value[1], Value[2], Int, Env].from_bound(
        bound^, .success_only(), Handler(construction^), memory
    )
