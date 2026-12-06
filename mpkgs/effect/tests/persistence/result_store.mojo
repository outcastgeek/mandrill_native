"""Typed complete outcomes and ordered batch reads through the real provider."""
from std.testing import assert_true, assert_equal
from effect.persistence.result_store import (
    read,
    write,
    remove,
    compare_exchange,
    read_many,
    StoredLookup,
)
from effect.persistence.persistable import Persistable, RecordPolicy
from effect.persistence.version import RecordVersion
from effect.persistence.types import (
    PersistenceError,
    MemoryStoreError,
    StoreCapacity,
    StoredValue,
)
from effect.persistence.memory_store.ordinary import MemoryKeyValueStore
from effect.persistence.keys import copy_store_bytes
from effect.core.computation import EffectConstruction
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.memory.buffer import PreparedValues
from effect.schema.issue import SchemaIssue
from effect.schema.context import ParseLimits
from effect.schema.variants.outcome_values import StoredOutcome
from effect.data.primary_key import KeyNamespace
from effect.time.duration import UtcMillis
from persistable import Value, Domain, Segments, codec
from ordinary_store import Environment


@fieldwise_init
struct Input(Movable, def() -> Value[0]):
    var value: Int64

    def __call__(self) -> Value[0]:
        return Value[0](self.value)


@fieldwise_init
struct Result(Movable, def() -> StoredOutcome[Value[1], Value[2]]):
    def __call__(self) -> StoredOutcome[Value[1], Value[2]]:
        return .success(Value[1](11))


@fieldwise_init
struct Inputs(Movable, def() raises MemoryError -> PreparedValues[Value[0]]):
    var memory: PreparedMemory

    def __call__(self) raises MemoryError -> PreparedValues[Value[0]]:
        var values = PreparedValues[Value[0]](self.memory, 2)
        values.append(Value[0](7))
        values.append(Value[0](8))
        return values^


def capacity(error: MemoryError) -> PersistenceError[MemoryStoreError]:
    return .codec(SchemaIssue.backing(error))


def main() raises:
    var memory = PreparedMemory(4096, 65536)
    var store = MemoryKeyValueStore.new(StoreCapacity.unbounded(), memory)
    var env = Environment(memory.try_clone(), store^)
    var namespace = KeyNamespace[Domain]("results", memory)
    var version: RecordVersion
    try:
        version = RecordVersion.new("v1", memory)
    except:
        raise Error("version")
    var record: Persistable[Value[0], Value[1], Value[2], Domain]
    try:
        record = Persistable[Value[0], Value[1], Value[2], Domain].with_policy(
            namespace^,
            RecordPolicy.new(
                version^, ParseLimits(65536, 32, 1024, 4096, 1024)
            ),
            Segments(memory.try_clone()),
            codec[1](memory),
            codec[2](memory),
            memory,
        )
    except:
        raise Error("definition")
    var construction = EffectConstruction[
        PersistenceError[MemoryStoreError], Environment
    ](memory.try_clone(), capacity)
    var saved = write[
        Environment, Value[0], Value[1], Value[2], Domain, Input, Result
    ](construction, record, Input(7), Result(), None)
    var saved_exit = saved._unsafe_run_exit(env)
    var revision: type_of(saved_exit^.take())
    try:
        revision = saved_exit^.take()
    except:
        raise Error("write")
    var lookup = read[Environment, Value[0], Value[1], Value[2], Domain, Input](
        construction, record, Input(7), UtcMillis(0)
    )
    var loaded = lookup._unsafe_run_exit(env)
    var found: StoredLookup[Value[1], Value[2]]
    try:
        found = loaded^.take()
    except:
        raise Error("read")
    assert_true(found.is_found())
    var batch = read_many[
        Environment, Value[0], Value[1], Value[2], Domain, Inputs
    ](construction, record, Inputs(memory.try_clone()), UtcMillis(0))
    var batch_exit = batch._unsafe_run_exit(env)
    var results: type_of(batch_exit^.take())
    try:
        results = batch_exit^.take()
    except:
        raise Error("read many")
    assert_equal(len(results), 2)
    var key = record.key(Value[0](7))
    var conditional = compare_exchange[Environment](
        construction, copy_store_bytes(key.as_bytes(), memory), revision, None
    )
    var conditional_exit = conditional._unsafe_run_exit(env)
    var exchanged: type_of(conditional_exit^.take())
    try:
        exchanged = conditional_exit^.take()
    except:
        raise Error("compare exchange")
    var removed = remove[
        Environment, Value[0], Value[1], Value[2], Domain, Input
    ](construction, record, Input(8))
    var removed_exit = removed._unsafe_run_exit(env)
    var missing: Bool
    try:
        missing = removed_exit^.take()
    except:
        raise Error("remove")
    assert_true(not missing)
