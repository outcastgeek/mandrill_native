"""Caller-planned cache key, entry, loader, notification and outcome storage."""
from std.sys import size_of
from .shared import (
    Cell,
    CellLease,
    CellPool,
    SharedValue,
    PreparedSharedValueReservation,
)
from .config import CacheCapacity
from .index import PreparedCacheIndex
from .entry import EntryKey
from .notification import CacheNotification
from .loader_layout import CacheLoaderDemand
from .prepared_outcome import (
    PreparedOutcomeCapacity,
    PreparedOutcomePool,
    PreparedOutcome,
    OutcomeStorage,
    cleanup_storage_bytes,
    prepare_cleanup,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    PreparedMemory,
    Partition,
    MemoryError,
    _checked_add,
    _checked_mul,
)
from ..memory.layout import MemoryLayout
from ..memory.cleanup import PreparedCleanupConfig, PreparedCleanupReservation
from ..runtime.cancellation import PreparedCancellationBank


struct _CacheKeys:
    pass


struct _CacheMaintenanceKeys:
    pass


struct _CacheEntries:
    pass


struct _CacheOrigin:
    pass


struct _CacheLoaderFrames:
    pass


struct _CacheChanged:
    pass


struct _CacheClosed:
    pass


def notification_storage_bytes(listeners: Int) raises MemoryError -> Int:
    var width = max(
        CacheNotification.state_layout().size(),
        CacheNotification.listener_storage_bytes(listeners),
    )
    return PreparedMemory.storage_bytes(2, width)


def prepare_notification[
    Tag: AnyType
](plan: MemoryPlan, listeners: Int) raises MemoryError -> CacheNotification:
    var width = max(
        CacheNotification.state_layout().size(),
        CacheNotification.listener_storage_bytes(listeners),
    )
    var region = plan.partition(Partition[Tag](2, width))
    return CacheNotification.prepare(region._memory, listeners)


@fieldwise_init
struct CacheKey[K: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var cell: Cell[Self.K]
    var origin: Cell[UInt8]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.cell.try_clone(), self.origin.try_clone())

    def value(self) -> ref[self.cell._owner] Self.K:
        return self.cell.value()

    def into_entry_key(deinit self) -> EntryKey[Self.K]:
        """Transfer the already validated immutable key without another retain.
        """
        return EntryKey[Self.K].from_prepared(self.cell^, self.origin^)


@fieldwise_init
struct PreparedCacheCapacity(Copyable, Movable):
    var retention: CacheCapacity
    var active: Int
    var lookups: Int
    var diagnostics: Int
    var observers: Int
    var keys: Int
    var entries: Int
    var values: Int
    var errors: Int
    var cleanup_outcomes: Int
    var maintenance_outcomes: Int
    var cleanup_entries: Int

    def validate(self) raises MemoryError:
        if (
            self.active <= 0
            or self.lookups <= 0
            or self.diagnostics <= 0
            or self.observers <= 0
            or self.keys <= 0
            or self.entries <= 0
            or self.values <= 0
            or self.errors <= 0
            or self.cleanup_outcomes <= 0
            or self.maintenance_outcomes <= 0
            or self.cleanup_entries < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        _ = self.retention_bound()

    def retention_bound(self) raises MemoryError -> Int:
        var maximum = self.retention.maximum()
        if not maximum:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        if maximum.value() > UInt(Int.max):
            raise MemoryError(MemoryError.ArithmeticOverflow)
        return Int(maximum.value())

    def outcomes(self) -> PreparedOutcomeCapacity:
        return PreparedOutcomeCapacity(
            self.active,
            self.values,
            self.errors,
            self.cleanup_outcomes,
            self.cleanup_entries,
        )

    def retirement_count(self) raises MemoryError -> Int:
        return _checked_add(self.maintenance_outcomes, 1)

    def settlement_listeners(self) raises MemoryError -> Int:
        return _checked_add(self.observers, self.retirement_count())

    def close_listeners(self) raises MemoryError -> Int:
        return _checked_add(self.observers, 1)

    def loader_frames(
        self, demand: CacheLoaderDemand
    ) raises MemoryError -> Int:
        return demand.cells(self.active)


@fieldwise_init
struct Payloads[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    T: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var keys: CellPool[Self.K]
    var maintenance_keys: CellPool[Self.K]
    var entries: CellPool[Self.T]
    var outcomes: PreparedOutcomePool[Self.A, Self.E]
    var loader: PreparedMemory
    var cancellation: PreparedCancellationBank
    var retirement: PreparedCleanupConfig[SharedValue[Self.E]]
    var retirement_controls: PreparedMemory
    var changed: CacheNotification
    var closed: CacheNotification
    var origin: Cell[UInt8]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.T]()

    def reserve_key(self) raises MemoryError -> CellLease[Self.K]:
        return self.keys.reserve()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.keys.try_clone(),
            self.maintenance_keys.try_clone(),
            self.entries.try_clone(),
            self.outcomes.try_clone(),
            self.loader.try_clone(),
            self.cancellation.try_clone(),
            self.retirement.try_clone(),
            self.retirement_controls.try_clone(),
            self.changed.try_clone(),
            self.closed.try_clone(),
            self.origin.try_clone(),
        )

    def reserve_maintenance_key(self) raises MemoryError -> CellLease[Self.K]:
        return self.maintenance_keys.reserve()

    def reserve_error(
        self,
    ) raises MemoryError -> PreparedSharedValueReservation[Self.E]:
        return self.outcomes.errors.reserve()

    def reserve_entry(self) raises MemoryError -> CellLease[Self.T]:
        return self.entries.reserve()

    def publish_key(
        self, var lease: CellLease[Self.K], var key: Self.K
    ) raises MemoryError -> CacheKey[Self.K]:
        var origin = self.origin.try_clone()
        return CacheKey[Self.K](lease^.publish(key^), origin^)

    def owns_key(self, key: CacheKey[Self.K]) -> Bool:
        return self.origin.same_cell(key.origin)

    def reserve_outcome(
        self,
    ) raises MemoryError -> OutcomeStorage[Self.A, Self.E]:
        return OutcomeStorage[Self.A, Self.E].from_prepared(
            self.outcomes.reserve()
        )

    def reserve_success(
        self,
    ) raises MemoryError -> OutcomeStorage[Self.A, Self.E]:
        return OutcomeStorage[Self.A, Self.E].from_prepared(
            self.outcomes.reserve_success()
        )

    def reserve_cleanup(
        self,
    ) raises MemoryError -> PreparedCleanupReservation[SharedValue[Self.E]]:
        return self.outcomes.cleanup.reserve_failures(self.outcomes.controls)

    def reserve_retirement(
        self,
    ) raises MemoryError -> PreparedCleanupReservation[SharedValue[Self.E]]:
        return self.retirement.reserve_failures(self.retirement_controls)


@fieldwise_init
struct PreparedCacheStorage[
    K: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    T: Movable & Deinitable,
    D: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var index: PreparedCacheIndex[Self.T, Self.D]
    var payloads: Payloads[Self.K, Self.A, Self.E, Self.T]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.index.try_clone(), self.payloads.try_clone())

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.D]()

    @staticmethod
    def storage_bytes(
        capacity: PreparedCacheCapacity, loader_demand: CacheLoaderDemand
    ) raises MemoryError -> Int:
        capacity.validate()
        var total = PreparedCacheIndex[Self.T, Self.D].storage_bytes(
            capacity.retention_bound(),
            capacity.active,
            capacity.lookups,
            capacity.diagnostics,
            capacity.observers,
        )
        total = _checked_add(
            total, CellPool[Self.K].storage_bytes(capacity.keys)
        )
        total = _checked_add(
            total, CellPool[Self.K].storage_bytes(capacity.maintenance_outcomes)
        )
        total = _checked_add(
            total, CellPool[Self.T].storage_bytes(capacity.entries)
        )
        total = _checked_add(
            total,
            PreparedOutcomePool[Self.A, Self.E].storage_bytes(
                capacity.outcomes()
            ),
        )
        total = _checked_add(
            total,
            PreparedCancellationBank.storage_bytes(
                capacity.entries, capacity.observers
            ),
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                capacity.loader_frames(loader_demand),
                loader_demand.layout.size(),
                max(CACHE_LINE_ALIGNMENT, loader_demand.layout.alignment()),
            ),
        )
        total = _checked_add(
            total,
            cleanup_storage_bytes[Self.E](
                capacity.retirement_count(), capacity.cleanup_entries
            ),
        )
        total = _checked_add(
            total, notification_storage_bytes(capacity.settlement_listeners())
        )
        total = _checked_add(
            total, notification_storage_bytes(capacity.close_listeners())
        )
        return _checked_add(total, CellPool[UInt8].storage_bytes(1))

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedCacheCapacity,
        loader_demand: CacheLoaderDemand,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity, loader_demand)
        var index = PreparedCacheIndex[Self.T, Self.D].prepare(
            plan,
            capacity.retention_bound(),
            capacity.active,
            capacity.lookups,
            capacity.diagnostics,
            capacity.observers,
        )
        var keys = plan.partition(
            Partition[_CacheKeys](
                capacity.keys,
                size_of[Self.K](),
                max(
                    CACHE_LINE_ALIGNMENT, CellPool[Self.K].layout().alignment()
                ),
            )
        )
        var maintenance = plan.partition(
            Partition[_CacheMaintenanceKeys](
                capacity.maintenance_outcomes,
                size_of[Self.K](),
                max(
                    CACHE_LINE_ALIGNMENT, CellPool[Self.K].layout().alignment()
                ),
            )
        )
        var entries = plan.partition(
            Partition[_CacheEntries](
                capacity.entries,
                size_of[Self.T](),
                max(
                    CACHE_LINE_ALIGNMENT, CellPool[Self.T].layout().alignment()
                ),
            )
        )
        var origin_region = plan.partition(
            Partition[_CacheOrigin](1, size_of[UInt8]())
        )
        var origin_pool = CellPool[UInt8](origin_region._memory)
        var origin = origin_pool.reserve().publish(UInt8(0))
        var loader = plan.partition(
            Partition[_CacheLoaderFrames](
                capacity.loader_frames(loader_demand),
                loader_demand.layout.size(),
                max(CACHE_LINE_ALIGNMENT, loader_demand.layout.alignment()),
            )
        )
        var cancellation = PreparedCancellationBank.prepare(
            plan, capacity.entries, capacity.observers
        )
        var outcomes = PreparedOutcomePool[Self.A, Self.E].prepare(
            plan, capacity.outcomes()
        )
        var retirement, retirement_controls = prepare_cleanup[Self.E](
            plan, capacity.retirement_count(), capacity.cleanup_entries
        )
        var changed = prepare_notification[_CacheChanged](
            plan, capacity.settlement_listeners()
        )
        var closed = prepare_notification[_CacheClosed](
            plan, capacity.close_listeners()
        )
        var payloads = Payloads[Self.K, Self.A, Self.E, Self.T](
            CellPool[Self.K](keys._memory),
            CellPool[Self.K](maintenance._memory),
            CellPool[Self.T](entries._memory),
            outcomes^,
            loader^._seal_backing(),
            cancellation^,
            retirement^,
            retirement_controls^,
            changed^,
            closed^,
            origin^,
        )
        return Self(index^, payloads^)
