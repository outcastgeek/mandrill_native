"""Prepared weak associations, retirement rows and the shared producer cache."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    MemoryPlan,
    MemoryError,
    SlotPool,
    _checked_add,
    _checked_mul,
)
from ...memory.buffer import PreparedValues
from ..storage import PreparedCacheStorage
from ..prepared import PreparedCacheCapacity
from ..policy import CacheCapacity
from ..loader_layout import CacheLoaderDemand
from ..index import _row_bytes, _prepare_rows
from .values import Key, StrongEntry
from .associations import Association


struct _Associations:
    pass


struct _Retirement:
    pass


@fieldwise_init
struct PreparedWeakCacheCapacity(Copyable, Movable):
    var associations: Int
    var active: Int
    var lookups: Int
    var diagnostics: Int
    var observers: Int

    def cache(self) raises MemoryError -> PreparedCacheCapacity:
        if (
            self.associations < 0
            or self.active <= 0
            or self.lookups <= 0
            or self.diagnostics <= 0
            or self.observers <= 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        var values = _checked_add(self.associations, self.active)
        var keys = _checked_add(values, self.lookups)
        var outcomes = _checked_add(
            _checked_add(self.active, self.lookups), self.diagnostics
        )
        var errors = _checked_mul(outcomes, _checked_add(self.diagnostics, 2))
        return PreparedCacheCapacity(
            CacheCapacity.no_retention(),
            self.active,
            self.lookups,
            self.diagnostics,
            self.observers,
            keys,
            values,
            values,
            errors,
            outcomes,
            self.lookups,
            self.diagnostics,
        )


@fieldwise_init
struct PreparedWeakCacheStorage[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime CacheStorage = PreparedCacheStorage[
        Key[Self.K, Self.A, Self.E], Self.A, Self.E
    ]
    comptime AssociationPool = SlotPool[
        PreparedValues[Association[Self.K, Self.A, Self.E]]
    ]
    comptime RetirementPool = SlotPool[
        PreparedValues[StrongEntry[Self.K, Self.A, Self.E]]
    ]

    var cache: Self.CacheStorage
    var associations: Self.AssociationPool
    var retirement: Self.RetirementPool
    var active: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def storage_bytes(
        capacity: PreparedWeakCacheCapacity, loader_demand: CacheLoaderDemand
    ) raises MemoryError -> Int:
        return Self.storage_bytes_with_cache(
            capacity.associations, capacity.cache(), loader_demand
        )

    @staticmethod
    def storage_bytes_with_cache(
        association_count: Int,
        cache: PreparedCacheCapacity,
        loader_demand: CacheLoaderDemand,
    ) raises MemoryError -> Int:
        if association_count < 0:
            raise MemoryError(MemoryError.InvalidRange)
        if cache.retention != CacheCapacity.no_retention():
            raise MemoryError(MemoryError.UnsupportedRunContract)
        var total = Self.CacheStorage.storage_bytes(cache, loader_demand)
        total = _checked_add(
            total,
            _row_bytes[Association[Self.K, Self.A, Self.E]](
                1, association_count
            ),
        )
        return _checked_add(
            total,
            _row_bytes[StrongEntry[Self.K, Self.A, Self.E]](
                1, association_count
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedWeakCacheCapacity,
        loader_demand: CacheLoaderDemand,
    ) raises MemoryError -> Self:
        return Self.prepare_with_cache(
            plan, capacity.associations, capacity.cache(), loader_demand
        )

    @staticmethod
    def prepare_with_cache(
        plan: MemoryPlan,
        association_count: Int,
        capacity: PreparedCacheCapacity,
        loader_demand: CacheLoaderDemand,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        _ = Self.storage_bytes_with_cache(
            association_count, capacity, loader_demand
        )
        var cache = Self.CacheStorage.prepare(plan, capacity, loader_demand)
        var associations = _prepare_rows[
            Association[Self.K, Self.A, Self.E], _Associations
        ](plan, 1, association_count)
        var retirement = _prepare_rows[
            StrongEntry[Self.K, Self.A, Self.E], _Retirement
        ](plan, 1, association_count)
        return Self(cache^, associations^, retirement^, capacity.active)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.cache.try_clone(),
            self.associations.try_clone(),
            self.retirement.try_clone(),
            self.active,
        )

    def take_parts(
        deinit self,
    ) -> Tuple[
        Self.CacheStorage, Self.AssociationPool, Self.RetirementPool, Int
    ]:
        return self.cache^, self.associations^, self.retirement^, self.active
