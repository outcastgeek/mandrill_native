"""Typed results through R's same explicitly durable provider."""
from .store import HasDurableKeyValueStore, ConditionalKeyValueStore
from .store_access import DurableStoreAccess
from .persistable import Persistable
from .types import PersistenceError, StoreRevision, StoredValue, CompareExchange
from .result_store import (
    StoredLookup,
    read_with_access,
    read_many_with_access,
    write_with_access,
    remove_with_access,
    compare_exchange_with_access,
)
from ..core.computation import HasMemory, Effect, EffectConstruction
from ..core.outcome import Outcome
from ..schema.variants.outcome_values import StoredOutcome
from ..data.primary_key import KeyDomain
from ..memory.buffer import PreparedValues
from ..memory.storage import MemoryError
from ..encoding.bytes import SharedPreparedBytes
from ..time.duration import UtcMillis


def read_durable[
    R: HasMemory & HasDurableKeyValueStore,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> I,
](
    construction: EffectConstruction[PersistenceError[R.DurableStore.Error], R],
    definition: Persistable[I, A, E, D],
    var input: F,
    now: UtcMillis,
) -> Effect[StoredLookup[A, E], PersistenceError[R.DurableStore.Error], R]:
    return read_with_access[DurableStoreAccess[R], R, I, A, E, D, F](
        construction, definition, input^, now
    )


def read_many_durable[
    R: HasMemory & HasDurableKeyValueStore,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() raises MemoryError -> PreparedValues[I],
](
    construction: EffectConstruction[PersistenceError[R.DurableStore.Error], R],
    definition: Persistable[I, A, E, D],
    var inputs: F,
    now: UtcMillis,
) -> Effect[
    PreparedValues[
        Outcome[StoredLookup[A, E], PersistenceError[R.DurableStore.Error]]
    ],
    PersistenceError[R.DurableStore.Error],
    R,
]:
    return read_many_with_access[DurableStoreAccess[R], R, I, A, E, D, F](
        construction, definition, inputs^, now
    )


def write_durable[
    R: HasMemory & HasDurableKeyValueStore,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> I,
    O: def() -> StoredOutcome[A, E],
](
    construction: EffectConstruction[PersistenceError[R.DurableStore.Error], R],
    definition: Persistable[I, A, E, D],
    var input: F,
    var outcome: O,
    expires_at: Optional[UtcMillis],
) -> Effect[StoreRevision, PersistenceError[R.DurableStore.Error], R]:
    return write_with_access[DurableStoreAccess[R], R, I, A, E, D, F, O](
        construction, definition, input^, outcome^, expires_at
    )


def remove_durable[
    R: HasMemory & HasDurableKeyValueStore,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> I,
](
    construction: EffectConstruction[PersistenceError[R.DurableStore.Error], R],
    definition: Persistable[I, A, E, D],
    var input: F,
) -> Effect[Bool, PersistenceError[R.DurableStore.Error], R]:
    return remove_with_access[DurableStoreAccess[R], R, I, A, E, D, F](
        construction, definition, input^
    )


def compare_exchange_durable[
    R: HasMemory & HasDurableKeyValueStore
](
    construction: EffectConstruction[PersistenceError[R.DurableStore.Error], R],
    var key: SharedPreparedBytes,
    expected: Optional[StoreRevision],
    var replacement: Optional[StoredValue],
) -> Effect[
    CompareExchange, PersistenceError[R.DurableStore.Error], R
] where conforms_to(
    R.DurableStore, ConditionalKeyValueStore
):
    return compare_exchange_with_access[DurableStoreAccess[R], R](
        construction, key^, expected, replacement^
    )
