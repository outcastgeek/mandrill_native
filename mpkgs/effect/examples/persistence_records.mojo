"""Versioned move-only records with an acknowledged conditional update."""
from effect.persistence import (
    Persistable,
    RecordPolicy,
    RecordVersion,
    StoredLookup,
    PersistenceError,
    MemoryKeyValueStore,
    MemoryStoreError,
    StoreCapacity,
    StoredValue,
    HasKeyValueStore,
    read,
    write,
    compare_exchange,
    copy_store_bytes,
)
from effect.core.computation import HasMemory, EffectConstruction
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.scalar import json_i64
from effect.schema.json import JsonValue
from effect.schema.issue import SchemaIssue
from effect.schema.context import ParseLimits
from effect.schema.variants.outcome_values import StoredOutcome
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    PreparedKeySegments,
    KeySegment,
    PreparedKeyError,
    KeyError,
)
from effect.time.duration import UtcMillis


# Distinct application roles remain move-only even with a small integer wire.
@fieldwise_init
struct RecordValue[role: Int](Movable):
    var number: Int64


comptime Request = RecordValue[0]
comptime Receipt = RecordValue[1]
comptime Rejected = RecordValue[2]


struct Orders(KeyDomain):
    comptime TAG = "orders"


comptime Definition = Persistable[Request, Receipt, Rejected, Orders]
comptime ErrorType = PersistenceError[MemoryStoreError]


@fieldwise_init
struct Decode[role: Int](
    Movable, def(JsonValue) -> Outcome[RecordValue[role], SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: JsonValue
    ) -> Outcome[RecordValue[Self.role], SchemaIssue]:
        try:
            return .success(
                RecordValue[Self.role](json_i64(self.memory).decode_ref(value))
            )
        except issue:
            return .failure(issue^)


@fieldwise_init
struct Encode[role: Int](
    Movable, def(RecordValue[role]) -> Outcome[JsonValue, SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: RecordValue[Self.role]
    ) -> Outcome[JsonValue, SchemaIssue]:
        try:
            return .success(json_i64(self.memory).encode_ref(value.number))
        except issue:
            return .failure(issue^)


def codec[
    role: Int
](memory: PreparedMemory) raises -> BoxedPureCodec[
    RecordValue[role], JsonValue
]:
    return BoxedPureCodec[RecordValue[role], JsonValue].new(
        Decode[role](memory.try_clone()),
        Encode[role](memory.try_clone()),
        memory,
    )


@fieldwise_init
struct Segments(
    Movable, def(Request) raises PreparedKeyError -> PreparedKeySegments
):
    var memory: PreparedMemory

    def __call__(
        self, input: Request
    ) raises PreparedKeyError -> PreparedKeySegments:
        if input.number < 0:
            raise PreparedKeyError.invalid(KeyError(KeyError.InvalidSegment))
        try:
            var parts = PreparedKeySegments(self.memory, 1)
            parts.append(KeySegment.unsigned(UInt64(input.number)))
            return parts^
        except failure:
            raise PreparedKeyError.refused(failure^)


def definition(memory: PreparedMemory) raises -> Definition:
    var namespace = KeyNamespace[Orders]("order-receipts", memory)
    var version: RecordVersion
    try:
        version = RecordVersion.new("receipt-v1", memory)
    except:
        raise Error("record compatibility identity")
    var limits = ParseLimits(65536, 32, 1024, 4096, 1024)
    try:
        return Definition.with_policy(
            namespace^,
            RecordPolicy.new(version^, limits),
            Segments(memory.try_clone()),
            codec[1](memory),
            codec[2](memory),
            memory,
        )
    except:
        raise Error("record definition")


@fieldwise_init
struct Input(Movable, def() -> Request):
    var order: Int64

    def __call__(self) -> Request:
        return Request(self.order)


@fieldwise_init
struct Successful(Movable, def() -> StoredOutcome[Receipt, Rejected]):
    var amount: Int64

    def __call__(self) -> StoredOutcome[Receipt, Rejected]:
        return .success(Receipt(self.amount))


@fieldwise_init
struct Environment(HasKeyValueStore, HasMemory):
    comptime Store = MemoryKeyValueStore
    var memory_owner: PreparedMemory
    var store: MemoryKeyValueStore

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner

    def key_value_store(ref self) -> ref[self] MemoryKeyValueStore:
        return self.store


def capacity(error: MemoryError) -> ErrorType:
    # This is the application's explicit construction-refusal policy.
    return .codec(SchemaIssue.backing(error))


def main() raises:
    var memory = PreparedMemory(2048, 65536)
    var store = MemoryKeyValueStore.new(StoreCapacity.unbounded(), memory)
    var environment = Environment(memory.try_clone(), store^)
    var records = definition(memory)
    var construction = EffectConstruction[ErrorType, Environment](
        memory.try_clone(), capacity
    )
    var save = write[
        Environment, Request, Receipt, Rejected, Orders, Input, Successful
    ](construction, records, Input(41), Successful(120), None)
    # Evaluating a description is an application decision. This example is
    # compile-only while the repository-wide execution deferral remains active.
    var saved = save._unsafe_run_exit(environment)
    try:
        _ = saved^.take()
    except:
        raise Error("record write did not return an acknowledgement")
    var load = read[Environment, Request, Receipt, Rejected, Orders, Input](
        construction, records, Input(41), UtcMillis(0)
    )
    var loaded = load._unsafe_run_exit(environment)
    var lookup: StoredLookup[Receipt, Rejected]
    try:
        lookup = loaded^.take()
    except:
        raise Error("record read failed")
    if lookup.is_missing():
        print("Order receipt is absent")
        return
    if lookup.is_expired():
        print("Order receipt has expired")
        return
    var found: type_of(lookup^.take_found())
    try:
        found = lookup^.take_found()
    except:
        raise Error("expected a found record")
    var revision, previous = found^
    print("Read storage revision", revision.value())
    var updated = StoredOutcome[Receipt, Rejected].success(Receipt(135))
    var encoded = records.encode(updated)
    var key = records.key(Request(41))
    var replacement = StoredValue(encoded^.into_storage(), None)
    var update = compare_exchange[Environment](
        construction,
        copy_store_bytes(key.as_bytes(), memory),
        revision,
        Optional(replacement^),
    )
    var completed = update._unsafe_run_exit(environment)
    var result: type_of(completed^.take())
    try:
        result = completed^.take()
    except:
        raise Error("conditional update was not acknowledged")
    if result.written:
        print("Updated receipt revision", result.revision.value().value())
    else:
        print("A concurrent writer changed the receipt")
