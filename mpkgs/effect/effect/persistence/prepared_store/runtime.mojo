"""Atomic prepared borrowed-byte operations; returned owners survive retirement."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.sys import size_of, align_of
from .types import (
    PreparedStoreCapacity,
    PreparedStoreError,
    PreparedStoredValue,
    PreparedStoreEntry,
    PreparedStoreRead,
    PreparedStoreBatch,
    PreparedBatchReadItem,
    _Bytes,
)
from .storage import (
    _State,
    _Record,
    _Rows,
    _Owner,
    _KeyData,
    _KeyCells,
    _ValueData,
    _ValueCells,
    _Batches,
    byte_pool,
    copy_bytes,
)
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    Partition,
    RegionKey,
    SharedSlot,
    SlotPool,
)
from ...memory.buffer import PreparedValues
from ...encoding.bytes import ByteBuffer
from ...cache.index import CacheList, _prepare_rows
from ...time.duration import UtcMillis
from ..types import StoreRevision, CompareExchange


def _equal(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    if len(left) != len(right):
        return False
    for index in range(len(left)):
        if left[index] != right[index]:
            return False
    return True


def _find(state: _State, key: Span[mut=False, UInt8, _]) -> Int:
    for index in range(len(state.rows.value())):
        if _equal(state.rows.value()._unsafe_at(index).key.as_span(), key):
            return index
    return -1


def _read(
    state: _State, key: Span[mut=False, UInt8, _], now: UtcMillis
) raises MemoryError -> PreparedStoreRead:
    var index = _find(state, key)
    if index < 0:
        return .missing()
    var entry = state.rows.value()._unsafe_at(index).entry.try_clone()
    if entry.value.expired(now):
        return .expired(entry^)
    return .found(entry^)


@fieldwise_init
struct PreparedMemoryKeyValueStore(Movable):
    var _state: SharedSlot[_State]
    var _keys: SlotPool[ByteBuffer]
    var _values: SlotPool[ByteBuffer]
    var _batches: SlotPool[PreparedValues[PreparedBatchReadItem]]

    @staticmethod
    def storage_bytes(
        capacity: PreparedStoreCapacity,
    ) raises MemoryError -> Int:
        return capacity.storage_bytes()

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PreparedStoreCapacity
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes()
        var rows = _prepare_rows[_Record, _Rows](
            plan, 1, capacity.entries
        ).try_checkout()
        var owners = plan.partition(
            Partition[_Owner](
                1,
                size_of[_State](),
                max(CACHE_LINE_ALIGNMENT, align_of[_State]()),
            )
        )
        var state = (
            owners.select(RegionKey[_Owner]())
            .reserve[_State]()
            .initialize(_State(BlockingSpinLock(), UInt64(0), rows^))
            .share()
        )
        var keys = byte_pool[_KeyData, _KeyCells](
            plan, capacity.key_slots, capacity.key_bytes
        )
        var values = byte_pool[_ValueData, _ValueCells](
            plan, capacity.value_slots, capacity.value_bytes
        )
        var batches = _prepare_rows[PreparedBatchReadItem, _Batches](
            plan, capacity.batches, capacity.keys_per_batch
        )
        return Self(state^, keys^, values^, batches^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._state.try_clone(),
            self._keys.try_clone(),
            self._values.try_clone(),
            self._batches.try_clone(),
        )

    def get(
        self, key: Span[mut=False, UInt8, _], now: UtcMillis
    ) raises MemoryError -> PreparedStoreRead:
        var pointer = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            return _read(pointer[], key, now)

    def get_many[
        KeyOrigin: ImmOrigin, KeysOrigin: ImmOrigin
    ](
        self,
        keys: Span[mut=False, Span[mut=False, UInt8, KeyOrigin], KeysOrigin],
        now: UtcMillis,
    ) raises MemoryError -> PreparedStoreBatch:
        var result = PreparedStoreBatch(self._batches.try_checkout())
        if len(keys) > result._row.value().capacity():
            raise MemoryError(
                MemoryError.CollectionReservationFailed,
                len(keys),
                result._row.value().capacity(),
            )
        var pointer = self._state._unsafe_mut_pointer()
        var failure: Optional[MemoryError] = None
        var declined: Optional[_Bytes] = None
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            for index in range(len(keys)):
                var key = copy_bytes(self._keys, keys[index])
                var read: PreparedStoreRead
                try:
                    read = _read(pointer[], keys[index], now)
                except error:
                    # Preserve the copied key until the consistent-read gate
                    # releases, as for all partially staged batch owners.
                    declined = key^
                    failure = error^
                    break
                result._row.value()._unsafe_append_reserved(
                    PreparedBatchReadItem(key^, read^)
                )
        _ = declined^
        if failure:
            raise failure.take()
        return result^

    def _commit[
        ByteOrigin: ImmOrigin
    ](
        self,
        mut state: _State,
        index: Int,
        key: Span[mut=False, UInt8, _],
        replacement: Optional[
            Tuple[Span[mut=False, UInt8, ByteOrigin], Optional[UtcMillis]]
        ],
    ) raises PreparedStoreError -> Tuple[
        StoreRevision, Optional[PreparedStoreEntry]
    ]:
        if (
            index < 0
            and replacement
            and len(state.rows.value()) == state.rows.value().capacity()
        ):
            raise .memory(MemoryError(MemoryError.NoSlot))
        if state.revision == UInt64.max:
            raise .revision_overflow()
        var next: StoreRevision
        try:
            next = StoreRevision(state.revision + 1)
        except:
            raise PreparedStoreError.revision_overflow()
        var retired: Optional[PreparedStoreEntry] = None
        if replacement:
            var value: PreparedStoredValue
            try:
                value = PreparedStoredValue(
                    copy_bytes(self._values, replacement.value()[0]),
                    replacement.value()[1].copy(),
                )
            except error:
                raise PreparedStoreError.memory(error)
            var entry = PreparedStoreEntry(value^, next)
            if index >= 0:
                var place = Pointer(
                    to=state.rows.value()._unsafe_at(index).entry
                )
                # The gate keeps this initialized field exclusive. Replace it
                # immediately, with no fallible operation between the moves.
                var old = place.unsafe_take_pointee()
                place.unsafe_write(entry^)
                retired = old^
            else:
                var copied: type_of(copy_bytes(self._keys, key))
                try:
                    copied = copy_bytes(self._keys, key)
                except error:
                    raise PreparedStoreError.memory(error)
                state.rows.value()._unsafe_append_reserved(
                    _Record(copied^, entry^)
                )
        elif index >= 0:
            var removed = CacheList[_Record]._remove(state.rows.value(), index)
            var record = removed.take()
            var removed_key, entry = record^.into_parts()
            _ = removed_key^
            retired = entry^
        state.revision = next.value()
        return next, retired^

    def put[
        ByteOrigin: ImmOrigin
    ](
        self,
        key: Span[mut=False, UInt8, _],
        bytes: Span[mut=False, UInt8, ByteOrigin],
        expires_at: Optional[UtcMillis] = None,
    ) raises PreparedStoreError -> StoreRevision:
        var pointer = self._state._unsafe_mut_pointer()
        var committed: Tuple[StoreRevision, Optional[PreparedStoreEntry]]
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            committed = self._commit(
                pointer[],
                _find(pointer[], key),
                key,
                Optional[
                    Tuple[
                        Span[mut=False, UInt8, ByteOrigin], Optional[UtcMillis]
                    ]
                ](value=(bytes, expires_at.copy())),
            )
        var revision, retired = committed^
        _ = retired^
        return revision

    def compare_exchange[
        ByteOrigin: ImmOrigin
    ](
        self,
        key: Span[mut=False, UInt8, _],
        expected: Optional[StoreRevision],
        replacement: Optional[
            Tuple[Span[mut=False, UInt8, ByteOrigin], Optional[UtcMillis]]
        ],
    ) raises PreparedStoreError -> CompareExchange:
        var pointer = self._state._unsafe_mut_pointer()
        var committed: Tuple[StoreRevision, Optional[PreparedStoreEntry]]
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            var index = _find(pointer[], key)
            var actual: Optional[StoreRevision] = None
            if index >= 0:
                actual = pointer[].rows.value()._unsafe_at(index).entry.revision
            var matches = actual.__bool__() == expected.__bool__()
            if matches and actual:
                matches = actual.value() == expected.value()
            if not matches:
                return CompareExchange.conflict(actual.copy())
            committed = self._commit(pointer[], index, key, replacement)
        var revision, retired = committed^
        _ = retired^
        return CompareExchange.written_at(revision)

    def remove(
        self, key: Span[mut=False, UInt8, _]
    ) -> Optional[PreparedStoreEntry]:
        var pointer = self._state._unsafe_mut_pointer()
        var removed: Optional[_Record] = None
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            var index = _find(pointer[], key)
            if index >= 0:
                removed = CacheList[_Record]._remove(
                    pointer[].rows.value(), index
                )
        if not removed:
            return None
        var record = removed.take()
        var retired_key, entry = record^.into_parts()
        _ = retired_key^
        return entry^

    def cleanup_expired(self, now: UtcMillis) -> Int:
        var pointer = self._state._unsafe_mut_pointer()
        var count = 0
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            var index = 0
            while index < len(pointer[].rows.value()):
                if (
                    pointer[]
                    .rows.value()
                    ._unsafe_at(index)
                    .entry.value.expired(now)
                ):
                    _ = CacheList[_Record]._remove(
                        pointer[].rows.value(), index
                    )
                    count += 1
                else:
                    index += 1
        return count
