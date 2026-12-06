"""A volatile-only environment cannot select a durable result-store path."""
from effect.persistence.durable_result_store import read_durable
from effect.persistence.store import HasKeyValueStore
from effect.persistence.memory_store.ordinary import MemoryKeyValueStore
from effect.persistence.types import MemoryStoreError, PersistenceError
from effect.persistence.persistable import Persistable
from effect.core.computation import HasMemory, EffectConstruction
from effect.memory.storage import PreparedMemory
from effect.time.duration import UtcMillis
from persistable import Value, Domain
from durable_result_store import Input


@fieldwise_init
struct Volatile(HasKeyValueStore, HasMemory):
    comptime Store = MemoryKeyValueStore
    var memory_owner: PreparedMemory
    var store: MemoryKeyValueStore

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner

    def key_value_store(ref self) -> ref[self] MemoryKeyValueStore:
        return self.store


def rejected(
    construction: EffectConstruction[
        PersistenceError[MemoryStoreError], Volatile
    ],
    definition: Persistable[Value[0], Value[1], Value[2], Domain],
):
    # expected-error: parameter 'R' has 'HasMemory & HasDurableKeyValueStore' type, but value has type 'AnyStruct[Volatile]'
    _ = read_durable[Volatile](construction, definition, Input(), UtcMillis(0))


def main():
    pass
