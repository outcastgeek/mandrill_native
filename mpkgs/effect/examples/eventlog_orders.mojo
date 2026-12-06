"""Cold order handling, recorded domain decisions and same-ID replay."""
from std.atomic import Atomic
from std.sys import size_of
from effect.eventlog import (
    EventDefinition,
    EventShape,
    EventCodecs,
    EventBinaryFormats,
    EventRunError,
    EventRunOutcome,
    AggregateEvent,
    HandledEvent,
    EventHandlerContext,
    MemoryEventJournal,
    MemoryJournalCapacity,
    MemoryJournalError,
    HasEventJournal,
    EventJournalId,
    AggregateId,
    EventId,
    EventGroupId,
    EventTag,
    EventVersion,
    JournalCursor,
)
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import Outcome
from effect.core.encoded import EncodedBytes
from effect.memory.storage import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    SharedSlot,
)
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.encoding.schema_binary import BinaryIdentity, BinaryLimits
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.scalar import json_i64
from effect.schema.json import JsonValue
from effect.schema.issue import SchemaIssue
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.time.duration import UtcMillis


# Each role is a distinct, move-only application type, even though this small
# example represents all three with an integer on the wire.
@fieldwise_init
struct OrderValue[role: Int](Movable):
    var number: Int64


comptime Quantity = OrderValue[0]
comptime Accepted = OrderValue[1]
comptime Rejected = OrderValue[2]
comptime Definition = EventDefinition[Quantity, Accepted, Rejected]
comptime RunError = EventRunError[MemoryJournalError, MemoryError]


@fieldwise_init
struct Decode[role: Int](
    Movable, def(JsonValue) -> Outcome[OrderValue[role], SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: JsonValue
    ) -> Outcome[OrderValue[Self.role], SchemaIssue]:
        try:
            return .success(
                OrderValue[Self.role](json_i64(self.memory).decode_ref(value))
            )
        except issue:
            return .failure(issue^)


@fieldwise_init
struct Encode[role: Int](
    Movable, def(OrderValue[role]) -> Outcome[JsonValue, SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: OrderValue[Self.role]
    ) -> Outcome[JsonValue, SchemaIssue]:
        try:
            return .success(json_i64(self.memory).encode_ref(value.number))
        except issue:
            return .failure(issue^)


def codec[
    role: Int
](memory: PreparedMemory) raises -> BoxedPureCodec[OrderValue[role], JsonValue]:
    var scalar = json_i64(memory)
    return BoxedPureCodec[OrderValue[role], JsonValue].with_ast(
        scalar.ast().try_clone(),
        Decode[role](memory.try_clone()),
        Encode[role](memory.try_clone()),
        memory,
    )


def name(
    text: StringSpan, names: PreparedBytePool, memory: PreparedMemory
) raises -> EncodedBytes:
    var bytes = names.checkout()
    bytes.extend(text.as_bytes())
    return EncodedBytes(bytes^.share(memory))


def definition(
    names: PreparedBytePool, memory: PreparedMemory
) raises -> Definition:
    var group_bytes = name("orders", names, memory)
    var tag_bytes = name("place", names, memory)
    var group: EventGroupId
    var tag: EventTag
    var version: EventVersion
    try:
        group = EventGroupId.from_bytes(group_bytes^)
        tag = EventTag.from_bytes(tag_bytes^)
    except:
        raise Error("invalid event identity")
    try:
        version = EventVersion(1)
    except:
        raise Error("invalid event version")
    var payload = BinaryIdentity.new("orders.quantity".as_bytes(), 1, memory)
    var success = BinaryIdentity.new("orders.accepted".as_bytes(), 1, memory)
    var error = BinaryIdentity.new("orders.rejected".as_bytes(), 1, memory)
    var formats = EventBinaryFormats(
        payload^, success^, error^, BinaryLimits(4096, 16, 128, 16, 1024)
    )
    var codecs = EventCodecs(
        codec[0](memory), codec[1](memory), codec[2](memory)
    )
    try:
        return Definition.new(
            EventShape(group^, tag^, version), codecs^, formats^, memory
        )
    except:
        raise Error("event definition refused")


struct ApplicationStorage:
    pass


struct Names:
    pass


struct Orders(KeyDomain):
    comptime TAG = "orders-example"


@fieldwise_init
struct Application(HasEventJournal, HasMemory):
    comptime Journal = MemoryEventJournal
    var controls: PreparedMemory
    var journal: MemoryEventJournal

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def event_journal(ref self) -> ref[self] MemoryEventJournal:
        return self.journal


@fieldwise_init
struct SelectOrder(Movable, def(Quantity) raises MemoryError -> AggregateId):
    var aggregate: AggregateId

    def __call__(self, quantity: Quantity) raises MemoryError -> AggregateId:
        return self.aggregate.try_clone()


def handler_memory(error: MemoryError) -> MemoryError:
    return error.copy()


def run_memory(error: MemoryError) -> RunError:
    # This application's selected admission diagnostic retains the full physical
    # failure in the pre-append handler error role, separately from journal errors.
    return .handler_before_append(error.copy())


@fieldwise_init
struct PlaceOrder(
    Movable,
    def(
        var EventHandlerContext, var SharedSlot[Quantity]
    ) -> Effect[Outcome[Accepted, Rejected], MemoryError, Application],
):
    var construction: EffectConstruction[MemoryError, Application]
    var calls: SharedSlot[Atomic[Int]]

    def __call__(
        self,
        var context: EventHandlerContext,
        var quantity: SharedSlot[Quantity],
    ) -> Effect[Outcome[Accepted, Rejected], MemoryError, Application]:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(1)
        var decision: Outcome[Accepted, Rejected]
        if quantity.value().number <= 0:
            decision = .failure(Rejected(quantity.value().number))
        else:
            decision = .success(Accepted(quantity.value().number))
        return .from_result_once_with_storage(
            self.construction, .success(decision^)
        )


def report(var result: EventRunOutcome[Accepted, Rejected]) raises:
    var recorded: Tuple[Outcome[Accepted, Rejected], JournalCursor]
    if result.is_committed():
        print("committed")
        try:
            recorded = result^.take_committed()
        except:
            raise Error("committed result")
    elif result.is_duplicate():
        print("replayed")
        try:
            recorded = result^.take_duplicate()
        except:
            raise Error("duplicate result")
    else:
        raise Error("unexpected journal decision")
    var outcome, cursor = recorded^
    print("cursor:", cursor.value())
    try:
        var accepted = outcome^.take()
        print("accepted quantity:", accepted.number)
    except rejected:
        print("rejected quantity:", rejected.number)


def main() raises:
    # One caller-selected plan funds application state, descriptions, encoded
    # values and the ordinary journal's growing collections.
    var plan = MemoryPlan(64 * 1024 * 1024)
    var region = plan.partition(Partition[ApplicationStorage](512, 65536))
    var memory = region.select(RegionKey[ApplicationStorage]()).try_clone()
    var names = PreparedBytePool(
        plan.partition(Partition[Names](4, size_of[ByteBuffer]())),
        memory,
        memory,
        64,
    )
    var journal = MemoryEventJournal.new(MemoryJournalCapacity(1, 8, 8), memory)
    var app = Application(memory.try_clone(), journal^)
    var namespace = KeyNamespace[Orders]("orders", memory)
    var key = StableKey[Orders].new(namespace, UInt64(1), memory)
    var journal_id = EventJournalId.from_stable(key.try_clone())
    var aggregate = AggregateId.from_stable(key.try_clone())
    var event_id = EventId.from_stable(key^)
    var calls = memory.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    var construction = EffectConstruction[RunError, Application](
        memory.try_clone(), run_memory
    )
    var body = EffectConstruction[MemoryError, Application](
        memory.try_clone(), handler_memory
    )
    var bound = AggregateEvent[Quantity, Accepted, Rejected].new(
        definition(names, memory), SelectOrder(aggregate^), memory
    )
    var handled = HandledEvent[
        Quantity, Accepted, Rejected, MemoryError, Application
    ].with_context(
        bound^,
        .success_and_domain_failure(),
        PlaceOrder(body^, calls.try_clone()),
        memory,
    )
    var quantity = memory.reserve[Quantity]().initialize(Quantity(3)).share()
    var order = handled.execute(
        construction,
        journal_id.try_clone(),
        event_id^,
        JournalCursor(0),
        UtcMillis(5),
        quantity^,
    )
    print("handler calls before evaluation:", calls.value().load())
    var first = order._unsafe_run_exit(app)
    var first_result: EventRunOutcome[Accepted, Rejected]
    try:
        first_result = first^.take()
    except:
        raise Error("order execution failed")
    report(first_result^)
    # Reusing the recipe keeps the same event ID and intent. Inspection decodes
    # the recorded result without invoking the business handler again.
    var replay = order._unsafe_run_exit(app)
    var replay_result: EventRunOutcome[Accepted, Rejected]
    try:
        replay_result = replay^.take()
    except:
        raise Error("replay failed")
    report(replay_result^)
    print("handler calls after replay:", calls.value().load())
    var next_key = StableKey[Orders].new(namespace, UInt64(2), memory)
    var next_id = EventId.from_stable(next_key^)
    var invalid = memory.reserve[Quantity]().initialize(Quantity(-1)).share()
    var rejected = handled.execute(
        construction,
        journal_id^,
        next_id^,
        JournalCursor(1),
        UtcMillis(6),
        invalid^,
    )
    var rejected_exit = rejected._unsafe_run_exit(app)
    var rejected_exit_result: EventRunOutcome[Accepted, Rejected]
    try:
        rejected_exit_result = rejected_exit^.take()
    except:
        raise Error("domain decision failed")
    report(rejected_exit_result^)
