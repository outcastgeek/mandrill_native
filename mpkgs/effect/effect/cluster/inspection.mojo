"""Role-checked inspection inputs over the canonical store snapshots and loans."""
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.identity import _ErasedIdentity
from ..memory.storage import MemoryError
from .typed import ClusterAddress, MemoryClusterMessageStore
from .identity import ClusterRequestId
from .types import ClusterError
from .memory_store.snapshots import (
    ProviderMessageScan as _RawScan,
    SavedMessage,
    MessageInspection,
    PreparedClusterSnapshot,
    PreparedClusterSnapshots,
)
from .memory_store.payload import PreparedClusterStoreError
from .memory_store import ordinary


struct MessageScan(Movable):
    """An addressed scan with a checked nonzero record limit."""

    var _address: ClusterAddress
    var _limit: Int

    def __init__(
        out self, *, var unsafe_address: ClusterAddress, unsafe_limit: Int
    ):
        """Unsafe: unsafe_limit must be positive, as checked by new."""
        self._address = unsafe_address^
        self._limit = unsafe_limit

    @staticmethod
    def new(
        var address: ClusterAddress, limit: Int
    ) raises ClusterError -> Self:
        if limit <= 0:
            raise ClusterError(ClusterError.CapacityExceeded)
        return Self(unsafe_address=address^, unsafe_limit=limit)

    def address(ref self) -> ref[self] ClusterAddress:
        return self._address

    def limit(self) -> Int:
        return self._limit

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_address=self._address.try_clone(), unsafe_limit=self._limit
        )

    def _erase(deinit self) -> _RawScan[_ErasedIdentity]:
        return _RawScan(self._address^._erase(), self._limit)


def inspect_message[
    n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[n, a, c, o],
    construction: EffectConstruction[PreparedClusterStoreError, R],
    var address: ClusterAddress,
    var request: ClusterRequestId,
) -> Effect[
    Optional[SavedMessage[_ErasedIdentity]], PreparedClusterStoreError, R
]:
    var identity = _ErasedIdentity.from_stable[
        ClusterRequestId.RoleType, ClusterRequestId.RoleType.ROLE_TAG
    ](request^)
    return store.inspect(construction, address^._erase(), identity^)


def scan_messages[
    n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[n, a, c, o],
    construction: EffectConstruction[PreparedClusterStoreError, R],
    var scan: MessageScan,
) -> Effect[MessageInspection[_ErasedIdentity], PreparedClusterStoreError, R]:
    return store.scan(construction, scan^._erase())


def inspect_prepared_message[
    n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[n, a, c, o],
    construction: EffectConstruction[PreparedClusterStoreError, R],
    var address: ClusterAddress,
    var request: ClusterRequestId,
) -> Effect[
    Optional[PreparedClusterSnapshot[_ErasedIdentity]],
    PreparedClusterStoreError,
    R,
]:
    var identity = _ErasedIdentity.from_stable[
        ClusterRequestId.RoleType, ClusterRequestId.RoleType.ROLE_TAG
    ](request^)
    return store.inspect_prepared(construction, address^._erase(), identity^)


def scan_prepared_messages[
    n: Int, a: Int, c: Int, o: Int, R: HasMemory
](
    store: MemoryClusterMessageStore[n, a, c, o],
    construction: EffectConstruction[PreparedClusterStoreError, R],
    var scan: MessageScan,
) -> Effect[
    PreparedClusterSnapshots[_ErasedIdentity], PreparedClusterStoreError, R
]:
    return store.scan_prepared(construction, scan^._erase())
