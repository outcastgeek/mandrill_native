"""Prepared handler execution and duplicate replay retain actual journal bytes."""
from std.testing import assert_true, assert_equal
from std.atomic import Atomic
from effect.eventlog.prepared_event_log import (
    PreparedEventWriter,
    PreparedEventCodec,
    PreparedEventLog,
)
from effect.eventlog.event_builder import EventShape, EventCodecError
from effect.eventlog.event_log import (
    EventInvocation,
    EventCommitPolicy,
    EventRunError,
)
from effect.eventlog.memory_journal_parts.prepared import (
    PreparedMemoryEventJournal,
    PreparedMemoryJournalCapacity,
    PreparedJournalError,
)
from effect.eventlog.memory_journal_parts.types import MemoryJournalCapacity
from effect.eventlog.types import (
    EventJournalId,
    AggregateId,
    EventId,
    EventGroupId,
    EventTag,
    EventVersion,
    JournalCursor,
    EventOutcomeKind,
)
from effect.core.outcome import Outcome, _Success, _Failure
from effect.core.computation import Effect, EffectConstruction
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
    HasMemory,
)
from effect.encoding.schema_binary import BinaryError
from effect.time.duration import UtcMillis
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.rpc.wire import _freeze


struct Domain(KeyDomain):
    comptime TAG = "prepared-event-log"


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct Problem(Movable):
    var code: Int


@fieldwise_init
struct HandlerError(Movable):
    var code: Int


@fieldwise_init
struct Environment(HasMemory):
    var controls: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


@fieldwise_init
struct Codec(PreparedEventCodec):
    comptime Payload = Value
    comptime Success = Value
    comptime DomainError = Problem

    def write_payload[
        origin: MutOrigin
    ](
        self, value: Value, mut output: PreparedEventWriter[origin]
    ) raises EventCodecError:
        var byte = UInt8(value.number)
        try:
            output.append(Span(unsafe_ptr=Pointer(to=byte), length=1))
        except error:
            raise EventCodecError.binary(BinaryError.backing(error))

    def write_outcome[
        origin: MutOrigin
    ](
        self,
        value: Outcome[Value, Problem],
        mut output: PreparedEventWriter[origin],
    ) raises EventCodecError:
        var number = 0
        if value.is_success():
            number = value._arm[_Success[Value]].value.number
        else:
            number = value._arm[_Failure[Problem]].error.code
        var byte = UInt8(number)
        try:
            output.append(Span(unsafe_ptr=Pointer(to=byte), length=1))
        except error:
            raise EventCodecError.binary(BinaryError.backing(error))

    def read_outcome(
        self, kind: EventOutcomeKind, input: Span[mut=False, UInt8, _]
    ) raises EventCodecError -> Outcome[Value, Problem]:
        if len(input) != 1:
            raise EventCodecError.binary(
                BinaryError.backing(MemoryError(MemoryError.InvalidRange))
            )
        if kind.is_succeeded():
            return .success(Value(Int(input[0])))
        return .failure(Problem(Int(input[0])))


def handler_memory(error: MemoryError) -> HandlerError:
    return HandlerError(error.code)


def run_memory(
    error: MemoryError,
) -> EventRunError[PreparedJournalError, HandlerError]:
    return .journal(PreparedJournalError.memory(error))


@fieldwise_init
struct Handler(
    Movable,
    def(
        var SharedSlot[Value],
    ) -> Effect[Outcome[Value, Problem], HandlerError, Environment],
):
    var count: SharedSlot[Atomic[Int]]
    var construction: EffectConstruction[HandlerError, Environment]

    def __call__(
        self, var payload: SharedSlot[Value]
    ) -> Effect[Outcome[Value, Problem], HandlerError, Environment]:
        _ = self.count._unsafe_mut_pointer()[].fetch_add(1)
        return .from_result_once_with_storage(
            self.construction,
            Outcome[Outcome[Value, Problem], HandlerError].success(
                Outcome[Value, Problem].success(
                    Value(payload.value().number + 1)
                )
            ),
        )


def main() raises:
    comptime assert not conforms_to(Value, Copyable)
    comptime assert not conforms_to(Problem, Copyable)
    comptime assert not conforms_to(Environment, Copyable)
    var controls = PreparedMemory(512, 65536)
    var plan = MemoryPlan(2 * 1024 * 1024)
    var capacity = PreparedMemoryJournalCapacity(
        MemoryJournalCapacity(1, 3, 3), 8, 32, 128, 2, 3
    )
    var journal = PreparedMemoryEventJournal.prepare(plan, controls, capacity)
    var namespace = KeyNamespace[Domain]("prepared-event", controls)
    var key = StableKey[Domain].new(namespace, UInt64(1), controls)
    var journal_id = EventJournalId.from_stable(key.try_clone())
    var aggregate = AggregateId.from_stable(key.try_clone())
    var event = EventId.from_stable(key^)
    var group_bytes = _freeze("group".as_bytes(), controls)
    var tag_bytes = _freeze("tag".as_bytes(), controls)
    var group: EventGroupId
    var tag: EventTag
    try:
        group = EventGroupId.from_bytes(group_bytes^)
    except:
        raise Error("group")
    try:
        tag = EventTag.from_bytes(tag_bytes^)
    except:
        raise Error("tag")
    var version: EventVersion
    try:
        version = EventVersion(1)
    except:
        raise Error("version")
    var log = PreparedEventLog[Codec].new(
        EventShape(group^, tag^, version),
        .success_and_domain_failure(),
        Codec(),
        controls,
    )
    var payload = controls.reserve[Value]().initialize(Value(3)).share()
    var count = controls.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    var construction = EffectConstruction[
        EventRunError[PreparedJournalError, HandlerError], Environment
    ](controls.try_clone(), run_memory)
    var handler = Handler(
        count.try_clone(),
        EffectConstruction[HandlerError, Environment](
            controls.try_clone(), handler_memory
        ),
    )
    var invocation = EventInvocation[Value](
        journal_id.try_clone(),
        aggregate.try_clone(),
        event.try_clone(),
        JournalCursor(0),
        UtcMillis(1),
        payload.try_clone(),
    )
    var effect = log.execute[HandlerError, Environment, Handler](
        construction, journal, invocation^, handler^
    )
    assert_equal(count.value().load(), 0)
    var env = Environment(controls.try_clone())
    var outcome = effect._unsafe_run_exit(env)
    var committed: type_of(outcome^.take())
    try:
        committed = outcome^.take()
    except:
        raise Error("execute")
    assert_true(committed.is_committed())
    var parts: Tuple[Outcome[Value, Problem], JournalCursor]
    try:
        parts = committed^.take_committed()
    except:
        raise Error("committed arm")
    var result, cursor = parts^
    var value: Value
    try:
        value = result^.take()
    except:
        raise Error("domain")
    assert_equal(value.number, 4)
    assert_equal(cursor.value(), UInt64(1))
    assert_equal(count.value().load(), 1)
    var duplicate_handler = Handler(
        count.try_clone(),
        EffectConstruction[HandlerError, Environment](
            controls.try_clone(), handler_memory
        ),
    )
    var duplicate_input = EventInvocation[Value](
        journal_id^,
        aggregate^,
        event^,
        JournalCursor(0),
        UtcMillis(1),
        payload^,
    )
    var duplicate = log.execute[HandlerError, Environment, Handler](
        construction, journal, duplicate_input^, duplicate_handler^
    )
    var replay = duplicate._unsafe_run_exit(env)
    var replayed: type_of(replay^.take())
    try:
        replayed = replay^.take()
    except:
        raise Error("replay")
    assert_true(replayed.is_duplicate())
    assert_equal(count.value().load(), 1)
