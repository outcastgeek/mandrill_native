"""Independent prepared Pool domains, carved from the selected R allocation."""
from std.sys import size_of, align_of
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import CleanupRecord
from ..memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from ..concurrent.semaphore import SemaphoreError
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    Region,
    RegionKey,
    SharedSlot,
    _checked_add,
    _checked_mul,
    WeakSlot,
)
from .lifecycle import _Entry
from .resource import _LeaseState, _ObservationIdentity
from .population import _Job, _Prepared


struct _Resources:
    pass


struct _Waiters:
    pass


struct _LeaseControls:
    pass


struct _LeaseObservers:
    pass


struct _PopulationCalls:
    pass


struct _PopulationControls:
    pass


struct _PopulationRows:
    pass


struct _WorkCleanupFrames:
    pass


struct _ShutdownCleanupFrames:
    pass


@fieldwise_init
struct _PreparedPoolRoles[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var resources: Optional[Region[_Resources]]
    var waiters: Optional[PreparedMemory]
    var lease_controls: Optional[PreparedMemory]
    var lease_observers: Optional[PreparedMemory]
    var population_calls: Optional[PreparedMemory]
    var population_controls: Optional[PreparedMemory]
    var population_rows: Optional[PreparedMemory]
    var cleanup_work: Optional[PreparedCleanupConfig[Self.E]]
    var cleanup_shutdown: Optional[PreparedCleanupConfig[Self.E]]
    var cleanup_entries: Int
    var on_error: def(SemaphoreError) thin -> Self.E
    var plan: Optional[MemoryPlan]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


def _validate(
    capacity: Int,
    waiters: Int,
    population_calls: Int,
    lease_controls: Int,
    cleanup_outcomes: Int,
    cleanup_entries: Int,
) raises MemoryError:
    if (
        capacity <= 0
        or waiters < 0
        or population_calls <= 0
        or lease_controls <= 0
        or cleanup_outcomes <= 0
        or cleanup_entries < 0
    ):
        raise MemoryError(MemoryError.InvalidRange)


def prepared_storage_bytes[
    T: Movable & Deinitable, E: Movable & Deinitable
](
    capacity: Int,
    waiters: Int,
    population_calls: Int,
    lease_controls: Int,
    cleanup_outcomes: Int,
    cleanup_entries: Int,
    *,
    row_slot_bytes: Int = 0,
    alignment: Int = CACHE_LINE_ALIGNMENT,
) raises MemoryError -> Int:
    """Physical role-region demand, including headers, records and padding.

    Native task/evaluator frames continue to use their selected execution R.
    Job and row payloads use their actual typed Mojo layouts. An optional larger
    row size class is charged in full. Stable shared acquisition/graph/scope
    records remain separately charged to the selected execution R.
    """
    _validate(
        capacity,
        waiters,
        population_calls,
        lease_controls,
        cleanup_outcomes,
        cleanup_entries,
    )
    var observer_count = _checked_mul(waiters, _checked_add(lease_controls, 1))
    var row_count = _checked_mul(_checked_mul(population_calls, 3), capacity)
    var row_width = max(
        row_slot_bytes,
        size_of[_Prepared[T, E]](),
        size_of[SharedSlot[_Job[E]]](),
    )
    var result = PreparedMemory.storage_bytes(0, 0, alignment)
    result = _checked_add(
        result,
        PreparedMemory.storage_bytes(
            capacity, size_of[_Entry[T, E]](), alignment
        ),
    )
    result = _checked_add(
        result,
        PreparedMemory.storage_bytes(
            waiters, size_of[WeakSlot[_LeaseState[T, E]]](), alignment
        ),
    )
    result = _checked_add(
        result,
        PreparedMemory.storage_bytes(
            lease_controls, size_of[WeakSlot[_LeaseState[T, E]]](), alignment
        ),
    )
    result = _checked_add(
        result,
        PreparedMemory.storage_bytes(
            observer_count, size_of[_ObservationIdentity[T, E]](), alignment
        ),
    )
    result = _checked_add(
        result, PreparedMemory.storage_bytes(population_calls, 0, alignment)
    )
    result = _checked_add(
        result,
        PreparedMemory.storage_bytes(capacity, size_of[_Job[E]](), alignment),
    )
    result = _checked_add(
        result, PreparedMemory.storage_bytes(row_count, row_width, alignment)
    )
    var frame = PreparedCleanupPool[E].frame_layout()
    result = _checked_add(
        result,
        PreparedCleanupPool[E].storage_bytes(
            cleanup_outcomes, cleanup_entries, alignment
        ),
    )
    result = _checked_add(
        result,
        PreparedMemory.storage_bytes(cleanup_outcomes, frame.size(), alignment),
    )
    result = _checked_add(
        result,
        PreparedCleanupPool[E].storage_bytes(1, cleanup_entries, alignment),
    )
    result = _checked_add(
        result, PreparedMemory.storage_bytes(1, frame.size(), alignment)
    )
    return result


struct PreparedPoolStorage[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Reusable startup policy; every provisioning uses new charged subregions.

    Counts are independent physical authorities. A refused lease-control or
    population-call checkout cannot spend unused resource or waiter capacity.
    """

    var memory: PreparedMemory
    var capacity: Int
    var waiters: Int
    var lease_controls: Int
    var population_calls: Int
    var cleanup_outcomes: Int
    var cleanup_entries: Int
    var on_error: def(SemaphoreError) thin -> Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        memory: PreparedMemory,
        capacity: Int,
        waiters: Int,
        lease_controls: Int,
        population_calls: Int,
        cleanup_outcomes: Int,
        cleanup_entries: Int,
        on_error: def(SemaphoreError) thin -> Self.E,
    ) raises MemoryError:
        _validate(
            capacity,
            waiters,
            population_calls,
            lease_controls,
            cleanup_outcomes,
            cleanup_entries,
        )
        self.memory = memory.try_clone()
        self.capacity = capacity
        self.waiters = waiters
        self.lease_controls = lease_controls
        self.population_calls = population_calls
        self.cleanup_outcomes = cleanup_outcomes
        self.cleanup_entries = cleanup_entries
        self.on_error = on_error

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.memory,
            self.capacity,
            self.waiters,
            self.lease_controls,
            self.population_calls,
            self.cleanup_outcomes,
            self.cleanup_entries,
            self.on_error,
        )

    def storage_bytes[
        T: Movable & Deinitable
    ](
        self, row_slot_bytes: Int = 0, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        return prepared_storage_bytes[T, Self.E](
            self.capacity,
            self.waiters,
            self.population_calls,
            self.lease_controls,
            self.cleanup_outcomes,
            self.cleanup_entries,
            row_slot_bytes=row_slot_bytes,
            alignment=alignment,
        )

    def _provision[
        T: Movable & Deinitable
    ](self, controls: PreparedMemory) raises MemoryError -> _PreparedPoolRoles[
        Self.E
    ]:
        var row_slot_bytes = max(
            size_of[_Prepared[T, Self.E]](), size_of[SharedSlot[_Job[Self.E]]]()
        )
        var alignment = controls._unsafe_header[].alignment
        if alignment < max(
            align_of[_Entry[T, Self.E]](),
            align_of[_LeaseState[T, Self.E]](),
            align_of[CleanupRecord[Self.E]](),
        ):
            raise MemoryError(MemoryError.UnsupportedAlignment)
        var plan = MemoryPlan(
            self.storage_bytes[T](row_slot_bytes, alignment),
            backing=self.memory,
            alignment=alignment,
        )
        var resources = plan.partition(
            Partition[_Resources](
                self.capacity, size_of[_Entry[T, Self.E]](), alignment
            )
        )
        var waiters = plan.partition(
            Partition[_Waiters](
                self.waiters,
                size_of[WeakSlot[_LeaseState[T, Self.E]]](),
                alignment,
            )
        )
        var leases = plan.partition(
            Partition[_LeaseControls](
                self.lease_controls,
                size_of[WeakSlot[_LeaseState[T, Self.E]]](),
                alignment,
            )
        )
        var observers = plan.partition(
            Partition[_LeaseObservers](
                _checked_mul(
                    self.waiters, _checked_add(self.lease_controls, 1)
                ),
                size_of[_ObservationIdentity[T, Self.E]](),
                alignment,
            )
        )
        var calls = plan.partition(
            Partition[_PopulationCalls](self.population_calls, 0, alignment)
        )
        var population = plan.partition(
            Partition[_PopulationControls](
                self.capacity, size_of[_Job[Self.E]](), alignment
            )
        )
        var rows = plan.partition(
            Partition[_PopulationRows](
                _checked_mul(
                    _checked_mul(self.population_calls, 3), self.capacity
                ),
                row_slot_bytes,
                alignment,
            )
        )
        var frame = PreparedCleanupPool[Self.E].frame_layout()
        var work_pool = PreparedCleanupPool[Self.E].prepare(
            plan, self.cleanup_outcomes, self.cleanup_entries, alignment
        )
        var work_frames = plan.partition(
            Partition[_WorkCleanupFrames](
                self.cleanup_outcomes, frame.size(), alignment
            )
        )
        var shutdown_pool = PreparedCleanupPool[Self.E].prepare(
            plan, 1, self.cleanup_entries, alignment
        )
        var shutdown_frames = plan.partition(
            Partition[_ShutdownCleanupFrames](1, frame.size(), alignment)
        )
        var work = PreparedCleanupConfig[Self.E].new(
            work_pool^, work_frames^._seal_backing()
        )
        var shutdown = PreparedCleanupConfig[Self.E].new(
            shutdown_pool^, shutdown_frames^._seal_backing()
        )
        var result = _PreparedPoolRoles[Self.E](
            resources^,
            waiters.select(RegionKey[_Waiters]()).try_clone(),
            leases.select(RegionKey[_LeaseControls]()).try_clone(),
            observers.select(RegionKey[_LeaseObservers]()).try_clone(),
            calls.select(RegionKey[_PopulationCalls]()).try_clone(),
            population.select(RegionKey[_PopulationControls]()).try_clone(),
            rows.select(RegionKey[_PopulationRows]()).try_clone(),
            work^,
            shutdown^,
            self.cleanup_entries,
            self.on_error,
            plan^,
        )
        return result^
