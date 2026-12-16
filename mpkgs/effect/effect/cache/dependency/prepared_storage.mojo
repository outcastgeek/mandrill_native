"""Prepared cache backing with an independent shared-value inventory."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    MemoryPlan,
    Partition,
    MemoryError,
    _checked_add,
    CACHE_LINE_ALIGNMENT,
)
from ..storage import PreparedCacheStorage, PreparedCacheIndex
from ..prepared import PreparedCacheCapacity
from ..loader_layout import CacheLoaderDemand
from ..shared import PreparedSharedValuePool, PreparedSharedValueReservation
from .errors import DependencyCacheError
from .prepared_values import PreparedDependencyValue


comptime PreparedDependencyPayloadIndex[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
] = PreparedCacheIndex[
    K, PreparedDependencyValue[A, D], DependencyCacheError[E]
]


struct _ValueCells:
    pass


@fieldwise_init
struct PreparedDependencyStorage[
    K: Movable & Deinitable,
    D: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var cache: PreparedCacheStorage[
        Self.K,
        PreparedDependencyValue[Self.A, Self.D],
        DependencyCacheError[Self.E],
    ]
    var values: PreparedSharedValuePool[Self.A]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.D]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def storage_bytes(
        cache: PreparedCacheCapacity,
        values: Int,
        loader_demand: CacheLoaderDemand,
    ) raises MemoryError -> Int:
        if values <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var backing = PreparedCacheStorage[
            Self.K,
            PreparedDependencyValue[Self.A, Self.D],
            DependencyCacheError[Self.E],
        ].storage_bytes(cache, loader_demand)
        return _checked_add(
            backing, PreparedSharedValuePool[Self.A].storage_bytes(values)
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        cache: PreparedCacheCapacity,
        values: Int,
        loader_demand: CacheLoaderDemand,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        _ = Self.storage_bytes(cache, values, loader_demand)
        var backing = PreparedCacheStorage[
            Self.K,
            PreparedDependencyValue[Self.A, Self.D],
            DependencyCacheError[Self.E],
        ].prepare(plan, cache, loader_demand)
        var layout = PreparedSharedValuePool[Self.A].layout()
        var region = plan.partition(
            Partition[_ValueCells](
                values,
                layout.size(),
                max(CACHE_LINE_ALIGNMENT, layout.alignment()),
            )
        )
        return Self(backing^, PreparedSharedValuePool[Self.A](region._memory))

    def take_parts(
        deinit self,
    ) -> Tuple[
        PreparedCacheStorage[
            Self.K,
            PreparedDependencyValue[Self.A, Self.D],
            DependencyCacheError[Self.E],
        ],
        PreparedSharedValuePool[Self.A],
    ]:
        return self.cache^, self.values^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.cache.try_clone(), self.values.try_clone())

    def reserve_value(
        self,
    ) raises MemoryError -> PreparedSharedValueReservation[Self.A]:
        return self.values.reserve()
