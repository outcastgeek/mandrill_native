"""Caller-selected memory retention and backing-record persistence policies."""
from ...time.schedule import Duration
from ...cache.policy import CacheCapacity, CachePolicy
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError


struct CorruptCacheRecord(Equatable, ImplicitlyCopyable):
    var _evict: Bool

    def __init__(out self, evict: Bool):
        self._evict = evict

    comptime Reject = Self(False)
    comptime EvictAndReload = Self(True)

    def is_evict_and_reload(self) -> Bool:
        return self._evict

    def __eq__(self, other: Self) -> Bool:
        return self._evict == other._evict


@fieldwise_init
struct PersistedCachePolicy(ImplicitlyCopyable):
    var persistent_ttl: Optional[Duration]
    var persist_failures: Bool
    var corrupt_record: CorruptCacheRecord


def _equal(left: NoneType, right: NoneType) -> Bool:
    return True


@fieldwise_init
struct PersistedCacheMemory[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var ttl: Optional[Duration]
    var _failure: CachePolicy[NoneType, Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def functions(
        ttl: Optional[Duration],
        capacity: CacheCapacity,
        cache_failure: def(Self.E) thin -> Bool,
    ) -> Self:
        return Self(
            ttl,
            CachePolicy[NoneType, Self.E].functions(
                capacity, _equal, cache_failure
            ),
        )

    @staticmethod
    def captured[
        C: Movable & Deinitable, failure: def(C, Self.E) thin -> Bool
    ](
        ttl: Optional[Duration],
        capacity: CacheCapacity,
        var capture: C,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            ttl,
            CachePolicy[NoneType, Self.E].captured[
                C, _equal_captured[C], failure
            ](capacity, capture^, controls),
        )

    def capacity(self) -> CacheCapacity:
        return self._failure.capacity

    def cache_failure(self, error: Self.E) -> Bool:
        return self._failure.cache_failure(error)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.ttl, self._failure.try_clone())


def _equal_captured[
    C: Movable & Deinitable
](capture: C, left: NoneType, right: NoneType) -> Bool:
    return True
