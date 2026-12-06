"""Move-only typed definitions, real binary envelopes and ordered validation."""
from std.testing import assert_equal, assert_true
from effect.eventlog.event_builder import (
    EventDefinition,
    EventShape,
    EventCodecs,
    EventBinaryFormats,
    EventCodecError,
)
from effect.eventlog.types import (
    EventJournalId,
    AggregateId,
    EventId,
    EventGroupId,
    EventTag,
    EventVersion,
    EventEnvelope,
)
from effect.eventlog.group import EventGroup, EventGroupError
from effect.eventlog.declarations import event, event_group
from effect.eventlog.handled_event import AggregateEvent
from effect.encoding.schema_binary import BinaryIdentity, BinaryLimits
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.core.encoded import EncodedBytes
from effect.core.outcome import Outcome
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
)
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.scalar import json_i64
from effect.schema.json import JsonValue
from effect.schema.issue import SchemaIssue
from effect.time.duration import UtcMillis
from std.sys import size_of


@fieldwise_init
struct Value[role: Int](Movable):
    var number: Int64


@fieldwise_init
struct Decode[role: Int](
    Movable, def(JsonValue) -> Outcome[Value[role], SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: JsonValue
    ) -> Outcome[Value[Self.role], SchemaIssue]:
        try:
            return .success(
                Value[Self.role](json_i64(self.memory).decode_ref(value))
            )
        except issue:
            return .failure(issue^)


@fieldwise_init
struct Encode[role: Int](
    Movable, def(Value[role]) -> Outcome[JsonValue, SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: Value[Self.role]
    ) -> Outcome[JsonValue, SchemaIssue]:
        try:
            return .success(json_i64(self.memory).encode_ref(value.number))
        except issue:
            return .failure(issue^)


def codec[
    role: Int
](memory: PreparedMemory) raises -> BoxedPureCodec[Value[role], JsonValue]:
    var scalar: type_of(json_i64(memory))
    try:
        scalar = json_i64(memory)
    except:
        raise Error("scalar")
    return BoxedPureCodec[Value[role], JsonValue].with_ast(
        scalar.ast().try_clone(),
        Decode[role](memory.try_clone()),
        Encode[role](memory.try_clone()),
        memory,
    )


@fieldwise_init
struct SelectAggregate(
    Movable, def(Value[0]) raises MemoryError -> AggregateId
):
    var id: AggregateId

    def __call__(self, payload: Value[0]) raises MemoryError -> AggregateId:
        return self.id.try_clone()


struct Names:
    pass


struct Keys(KeyDomain):
    comptime TAG = "event-builder"


def name(
    text: StringSpan, pool: PreparedBytePool, memory: PreparedMemory
) raises -> EncodedBytes:
    var bytes = pool.checkout()
    bytes.extend(text.as_bytes())
    return EncodedBytes(bytes^.share(memory))


comptime Definition = EventDefinition[Value[0], Value[1], Value[2]]


def make_definition(
    memory: PreparedMemory, tag_name: StringSpan = "charged"
) raises -> Definition:
    var plan = MemoryPlan(1024 * 1024, backing=memory)
    var names = PreparedBytePool(
        plan.partition(Partition[Names](8, size_of[ByteBuffer]())),
        memory,
        memory,
        64,
    )
    var group: EventGroupId
    var tag: EventTag
    var group_bytes = name("billing", names, memory)
    try:
        group = EventGroupId.from_bytes(group_bytes^)
    except:
        raise Error("group")
    var tag_bytes = name(tag_name, names, memory)
    try:
        tag = EventTag.from_bytes(tag_bytes^)
    except:
        raise Error("tag")
    var version: EventVersion
    try:
        version = EventVersion(1)
    except:
        raise Error("version")
    var payload_format: BinaryIdentity
    var success_format: BinaryIdentity
    var error_format: BinaryIdentity
    var limits: BinaryLimits
    try:
        payload_format = BinaryIdentity.new(
            "charge.payload".as_bytes(), 1, memory
        )
        success_format = BinaryIdentity.new(
            "charge.success".as_bytes(), 1, memory
        )
        error_format = BinaryIdentity.new("charge.error".as_bytes(), 1, memory)
        limits = BinaryLimits(4096, 16, 128, 16, 1024)
    except:
        raise Error("binary formats")
    var shape = EventShape(group.try_clone(), tag.try_clone(), version)
    var codecs = EventCodecs(
        codec[0](memory), codec[1](memory), codec[2](memory)
    )
    var formats = EventBinaryFormats(
        payload_format^, success_format^, error_format^, limits
    )
    var definition: EventDefinition[Value[0], Value[1], Value[2]]
    var group_id, tag_id, event_version = shape^.into_parts()
    var payload_codec, success_codec, error_codec = codecs^.into_parts()
    var payload_identity, success_identity, error_identity, binary_limits = (
        formats^.into_parts()
    )
    try:
        definition = event(
            group_id^,
            tag_id^,
            event_version,
            payload_codec^,
            success_codec^,
            error_codec^,
            payload_identity^,
            success_identity^,
            error_identity^,
            binary_limits,
            memory,
        )
    except:
        raise Error("definition")
    return definition^


def main() raises:
    var memory = PreparedMemory(2048, 65536)
    var definition = make_definition(memory)
    var group = definition.group().try_clone()
    var tag = definition.tag().try_clone()
    var version = definition.version()
    var registered: EventGroup[2]
    var group_id = group.try_clone()
    try:
        registered = EventGroup[2].from_event(group_id^, definition)
    except:
        raise Error("event group")
    assert_true(registered.contains(group, tag, version))
    var duplicate = False
    try:
        registered.register(definition)
    except error:
        duplicate = error.code == EventGroupError.DuplicateTag
    assert_true(duplicate)
    var ordinary_id = group.try_clone()
    var ordinary: EventGroup[]
    try:
        ordinary = event_group(ordinary_id^, definition, memory)
    except:
        raise Error("ordinary group")
    assert_true(ordinary.contains(tag, version))
    var namespace: type_of(KeyNamespace[Keys]("events", memory))
    try:
        namespace = KeyNamespace[Keys]("events", memory)
    except:
        raise Error("namespace")
    var key: type_of(StableKey[Keys].new(namespace, UInt64(1), memory))
    try:
        key = StableKey[Keys].new(namespace, UInt64(1), memory)
    except:
        raise Error("key")
    var next_definition = make_definition(memory, "refunded")
    var aggregate_view = AggregateEvent[Value[0], Value[1], Value[2]].new(
        next_definition^,
        SelectAggregate(AggregateId.from_stable(key.try_clone())),
        memory,
    )
    var views = Tuple(make_definition(memory), aggregate_view^)
    var tuple_id = group.try_clone()
    var declared: EventGroup[]
    try:
        declared = event_group(tuple_id^, views, memory)
    except:
        raise Error("tuple event group")
    assert_true(declared.contains(tag, version))
    assert_true(declared.contains(views[1].definition().tag(), version))
    var journal = EventJournalId.from_stable(key.try_clone())
    var aggregate = AggregateId.from_stable(key.try_clone())
    var id = EventId.from_stable(key^)
    var payload = Value[0](3)
    for failed in range(2):
        var result: Outcome[Value[1], Value[2]]
        if failed == 0:
            result = .success(Value[1](7))
        else:
            result = .failure(Value[2](9))
        var envelope: EventEnvelope
        var next_journal = journal.try_clone()
        var next_aggregate = aggregate.try_clone()
        var next_id = id.try_clone()
        try:
            envelope = definition.envelope(
                next_journal^,
                next_aggregate^,
                next_id^,
                payload,
                result,
                UtcMillis(4),
            )
        except:
            raise Error("envelope")
        assert_true(
            envelope.group == group
            and envelope.tag == tag
            and envelope.version == version
        )
        var decoded: Value[0]
        try:
            decoded = definition.decode_payload(envelope)
        except:
            raise Error("payload")
        assert_equal(decoded.number, 3)
        var outcome: Outcome[Value[1], Value[2]]
        try:
            outcome = definition.decode_outcome(envelope)
        except:
            raise Error("outcome")
        var actual: Int64
        try:
            actual = outcome^.take().number
        except error:
            actual = error.number
        assert_equal(actual, Int64(7) if failed == 0 else Int64(9))
    var without: EventEnvelope
    try:
        without = definition.envelope(
            journal^, aggregate^, id^, payload, None, UtcMillis(4)
        )
    except:
        raise Error("payload-only envelope")
    var missing = False
    try:
        _ = definition.decode_outcome(without)
    except error:
        missing = error.is_missing_outcome()
    assert_true(missing)
    var other_plan = MemoryPlan(1024 * 1024, backing=memory)
    var other_pool = PreparedBytePool(
        other_plan.partition(Partition[Names](1, size_of[ByteBuffer]())),
        memory,
        memory,
        64,
    )
    var other_name = name("other", other_pool, memory)
    try:
        without.group = EventGroupId.from_bytes(other_name^)
    except:
        raise Error("other group")
    var mismatch = False
    try:
        _ = definition.decode_payload(without)
    except error:
        mismatch = error.is_group_mismatch()
    assert_true(mismatch)
    without.group = group.try_clone()
    var other_tag = name("other-tag", other_pool, memory)
    try:
        without.tag = EventTag.from_bytes(other_tag^)
    except:
        raise Error("other tag")
    mismatch = False
    try:
        _ = definition.decode_payload(without)
    except error:
        mismatch = error.is_tag_mismatch()
    assert_true(mismatch)
    without.tag = tag.try_clone()
    try:
        without.version = EventVersion(2)
    except:
        raise Error("other version")
    mismatch = False
    try:
        _ = definition.decode_payload(without)
    except error:
        mismatch = error.is_version_mismatch()
    assert_true(mismatch)
