"""Native declarations delegate to the canonical typed EventLog descriptors."""
from std.builtin.tuple import __TupleLike
from std.builtin.rebind import rebind
from .types import EventGroupId, EventTag, EventVersion, AggregateId
from .event_builder import (
    EventShape,
    EventCodecs,
    EventBinaryFormats,
    EventDefinition,
    EventCodecError,
)
from .definition_view import EventDefinitionView
from .group import EventGroup, EventGroupError
from .handled_event import AggregateEvent, HandledEvent, EventHandlerContext
from .event_log import EventCommitPolicy
from .provider import HasEventJournal
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.json import JsonValue
from ..encoding.schema_binary import BinaryIdentity, BinaryLimits, BinaryError
from ..core.computation import Effect, HasMemory
from ..core.outcome import Outcome
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot


def event[
    P: Movable & Deinitable, A: Movable & Deinitable, D: Movable & Deinitable
](
    var group: EventGroupId,
    var tag: EventTag,
    version: EventVersion,
    var payload: BoxedPureCodec[P, JsonValue],
    var success: BoxedPureCodec[A, JsonValue],
    var error: BoxedPureCodec[D, JsonValue],
    var payload_identity: BinaryIdentity,
    var success_identity: BinaryIdentity,
    var error_identity: BinaryIdentity,
    limits: BinaryLimits,
    memory: PreparedMemory,
) raises EventCodecError -> EventDefinition[P, A, D]:
    return EventDefinition[P, A, D].new(
        EventShape(group^, tag^, version),
        EventCodecs(payload^, success^, error^),
        EventBinaryFormats(
            payload_identity^, success_identity^, error_identity^, limits
        ),
        memory,
    )


def event[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    Select: def(P) raises MemoryError -> AggregateId,
](
    var group: EventGroupId,
    var tag: EventTag,
    version: EventVersion,
    var payload: BoxedPureCodec[P, JsonValue],
    var success: BoxedPureCodec[A, JsonValue],
    var error: BoxedPureCodec[D, JsonValue],
    var payload_identity: BinaryIdentity,
    var success_identity: BinaryIdentity,
    var error_identity: BinaryIdentity,
    limits: BinaryLimits,
    var aggregate: Select,
    memory: PreparedMemory,
) raises EventCodecError -> AggregateEvent[P, A, D]:
    var definition = event(
        group^,
        tag^,
        version,
        payload^,
        success^,
        error^,
        payload_identity^,
        success_identity^,
        error_identity^,
        limits,
        memory,
    )
    try:
        return AggregateEvent[P, A, D].new(definition^, aggregate^, memory)
    except failure:
        raise EventCodecError.binary(BinaryError.backing(failure))


def event_group[
    D: EventDefinitionView
](
    var group: EventGroupId, first: D, memory: PreparedMemory
) raises EventGroupError -> EventGroup[]:
    """A nonempty declaration; register_definition appends further typed views.
    """
    return EventGroup[].from_definition(group^, first, memory)


def event_group[
    Items: __TupleLike & Movable & Deinitable
](
    var group: EventGroupId, events: Items, memory: PreparedMemory
) raises EventGroupError -> EventGroup[]:
    """Evaluate a nonempty heterogeneous tuple once, then register in order."""
    comptime elements = TypeList[Trait=AnyType, Items.__element_types]()
    comptime assert (
        Items == Tuple[*elements]
    ), "event declarations require a tuple of typed definition views"
    comptime assert len(elements) > 0, "event group requires a definition"
    comptime for index in range(len(elements)):
        comptime assert conforms_to(
            elements[index], EventDefinitionView
        ), "event group entries require typed definitions"
    ref values = rebind[Tuple[*elements]](events)
    var result: EventGroup[]
    try:
        result = EventGroup[].new(group^, memory)
    except refusal:
        raise EventGroupError.refused(refusal^)
    comptime for index in range(len(elements)):
        comptime if conforms_to(elements[index], EventDefinitionView):
            result.register_definition(values[index])
    return result^


def handled_event[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    F: def(var SharedSlot[P]) -> Effect[Outcome[A, D], H, R],
](
    var definition: AggregateEvent[P, A, D],
    commit: EventCommitPolicy,
    var handler: F,
    memory: PreparedMemory,
) raises MemoryError -> HandledEvent[P, A, D, H, R]:
    return HandledEvent[P, A, D, H, R].from_bound(
        definition^, commit, handler^, memory
    )


def handled_event[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    Select: def(P) raises MemoryError -> AggregateId,
    F: def(var SharedSlot[P]) -> Effect[Outcome[A, D], H, R],
](
    var definition: EventDefinition[P, A, D],
    var aggregate: Select,
    commit: EventCommitPolicy,
    var handler: F,
    memory: PreparedMemory,
) raises MemoryError -> HandledEvent[P, A, D, H, R]:
    return HandledEvent[P, A, D, H, R].new(
        definition^, aggregate^, commit, handler^, memory
    )


def handled_event_with_context[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    F: def(var EventHandlerContext, var SharedSlot[P]) -> Effect[
        Outcome[A, D], H, R
    ],
](
    var definition: AggregateEvent[P, A, D],
    commit: EventCommitPolicy,
    var handler: F,
    memory: PreparedMemory,
) raises MemoryError -> HandledEvent[P, A, D, H, R]:
    return HandledEvent[P, A, D, H, R].with_context(
        definition^, commit, handler^, memory
    )


def handled_event_with_context[
    P: Movable & Deinitable,
    A: Movable & Deinitable,
    D: Movable & Deinitable,
    H: Movable & Deinitable,
    R: HasMemory & HasEventJournal,
    Select: def(P) raises MemoryError -> AggregateId,
    F: def(var EventHandlerContext, var SharedSlot[P]) -> Effect[
        Outcome[A, D], H, R
    ],
](
    var definition: EventDefinition[P, A, D],
    var aggregate: Select,
    commit: EventCommitPolicy,
    var handler: F,
    memory: PreparedMemory,
) raises MemoryError -> HandledEvent[P, A, D, H, R]:
    return HandledEvent[P, A, D, H, R].with_context(
        AggregateEvent[P, A, D].new(definition^, aggregate^, memory),
        commit,
        handler^,
        memory,
    )
