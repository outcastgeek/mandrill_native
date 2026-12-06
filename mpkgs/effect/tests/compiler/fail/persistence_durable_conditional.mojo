"""Durability alone does not warrant conditional mutation."""
from effect.persistence.durable_result_store import compare_exchange_durable
from effect.persistence.store import (
    DurableKeyValueStore,
    HasDurableKeyValueStore,
)
from effect.persistence.types import StoreRequest, PersistenceError
from effect.core.computation import HasMemory, EffectConstruction
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.encoding.bytes import SharedPreparedBytes
from std.atomic import Atomic
from durable_result_store import Backend, Operation


@fieldwise_init
struct PlainDurable(DurableKeyValueStore):
    comptime Error = Backend
    comptime Operation = Operation
    var count: SharedSlot[Atomic[Int]]
    var memory_owner: PreparedMemory

    def start(self, var request: StoreRequest) raises MemoryError -> Operation:
        return Operation(
            self.count.try_clone(),
            request^,
            False,
            self.memory_owner.try_clone(),
        )


@fieldwise_init
struct Environment(HasDurableKeyValueStore, HasMemory):
    comptime DurableStore = PlainDurable
    var memory_owner: PreparedMemory
    var store: PlainDurable

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner

    def durable_key_value_store(ref self) -> ref[self] PlainDurable:
        return self.store


def rejected(
    construction: EffectConstruction[PersistenceError[Backend], Environment],
    var key: SharedPreparedBytes,
):
    # expected-error: expected 'conforms_to(R.DurableStore, ConditionalKeyValueStore)'
    _ = compare_exchange_durable[Environment](construction, key^, None, None)


def main():
    pass
