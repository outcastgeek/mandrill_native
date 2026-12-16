"""Shared prepared resolver storage with one exclusive pending-index binding."""
from std.atomic import Atomic
from std.sys import size_of
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import HasMemory, Exit, _PendingFrame, Effect
from ..core.outcome import ErrorMapRefusal, RuntimeErrorMapTarget, CleanupRecord
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    SharedSlot,
    SharedErasedLease,
    MemoryError,
    SlotPool,
    Reservation,
)
from ..runtime.max_cpu import HasMAXTaskProvider, RawEffectFiberOperation
from ._request_capacity import PreparedResolverCapacity
from ._request_cancel import _cancellation_bytes, _prepare_cancellations
from ..runtime.cancellation import PreparedCancellationBank
from ._request_storage import _PreparedPools, _add, _mul, _partition_charge
from ._request_index import _PendingEntry, _IndexState, _GroupSettlement
from ._request_observation import _ObservationSource
from ._request_roles import RequestResolverError, _PublicationFailure
from ._request_publish import _PublishingLoader, _Publisher
from ._request_native import _TakeRequestOperation
from ._request_loader import _LoaderCell, _LoaderEnvironment
from ._request_group import _RequestGroup
from ._request_fork import (
    _RequestForkOperation,
    _request_fork_layout,
    _request_fork_cells,
)
from ..scope.owner import _ResourceCell, _Child
from ..memory.layout import MemoryLayout
from ..concurrent.deferred import _State as _DeferredState
from .request_batch import _Position, _Table, _BatchIdentity


struct _ResolverControlTag:
    pass


struct _IndexStorage[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var control: PreparedMemory
    var pools: Optional[_PreparedPools[Self.A, Self.E]]
    var cancellations: Optional[SlotPool[PreparedCancellationBank]]
    var capacity: PreparedResolverCapacity
    var claimed: Atomic[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var control: PreparedMemory,
        var pools: Optional[_PreparedPools[Self.A, Self.E]],
        capacity: PreparedResolverCapacity,
        var cancellations: Optional[SlotPool[PreparedCancellationBank]] = None,
    ):
        self.control = control^
        self.pools = pools^
        self.cancellations = cancellations^
        self.capacity = capacity.copy()
        self.claimed = Atomic(Int64(0))


struct _IndexClaim[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var storage: SharedSlot[_IndexStorage[Self.Q, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_IndexStorage[Self.Q, Self.A, Self.E]]()

    def __init__(
        out self, var storage: SharedSlot[_IndexStorage[Self.Q, Self.A, Self.E]]
    ):
        self.storage = storage^

    def __deinit__(deinit self):
        self.storage._unsafe_mut_pointer()[].claimed.store(0)
        _ = self.storage^


struct PreparedResolverIndex[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _storage: SharedSlot[_IndexStorage[Self.Q, Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_IndexStorage[Self.Q, Self.A, Self.E]]()

    def __init__(
        out self,
        *,
        var unsafe_storage: SharedSlot[_IndexStorage[Self.Q, Self.A, Self.E]],
    ):
        self._storage = unsafe_storage^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_storage=self._storage.try_clone())

    def capacity(self) -> PreparedResolverCapacity:
        return self._storage.value().capacity.copy()

    @staticmethod
    def _records(
        capacity: PreparedResolverCapacity, prepared_batches: Bool = False
    ) raises MemoryError -> Int:
        capacity.validate()
        var observers = _mul(capacity.invocations, capacity.requests_per_batch)
        var records = _add(capacity.pending, observers)
        var batches = _add(capacity.pending, capacity.invocations)
        var width = capacity.requests_per_batch
        comptime Entry = SharedSlot[_PendingEntry[Self.A, Self.E]]
        comptime Error = RequestResolverError[Self.E]
        # Storage owner, exclusive binding and pending-index state; the
        # resolver root and its release registration use construction R.
        var total = 3
        total = _add(
            total,
            Self._control_spans(
                _mul(capacity.pending, size_of[Optional[Entry]]())
            ),
        )
        total = _add(
            total,
            Self._control_spans(_mul(batches, size_of[Optional[Entry]]())),
        )
        # A pending generation owns its Deferred and entry; each invocation
        # position reserves an independent refusal-source carrier.
        total = _add(total, _mul(records, 2))
        total = _add(total, observers)
        # Native fork inventory; wrapper cell + two recipe cells + output and
        # pending cells; group, publisher, settlement, completion hook; table
        # and publication carrier. Identity aliases need no new control cell.
        var per_group = _add(_request_fork_cells(), _add(5, _add(4, 2)))
        total = _add(total, _mul(batches, per_group))
        var vectors = Self._control_spans(_mul(width, size_of[Entry]()))
        vectors = _add(
            vectors,
            Self._control_spans(
                _mul(width, size_of[SharedSlot[_GroupSettlement]]())
            ),
        )
        vectors = _add(
            vectors,
            Self._control_spans(
                _mul(width, size_of[_Position[Self.Q, Self.A, Self.E]]())
            ),
        )
        vectors = _add(
            vectors,
            Self._control_spans(
                _mul(width, size_of[Exit[SharedSlot[Self.A], Error]]())
            ),
        )
        if width:
            vectors = _add(
                vectors,
                Self._control_spans(max(1, _mul(width, size_of[Self.Q]()))),
            )
        total = _add(total, _mul(batches, vectors))
        # An ordinary collector uses control even when batch pools exist.
        total = _add(
            total,
            _mul(
                capacity.invocations,
                Self._control_spans(Self._result_bytes(capacity)),
            ),
        )
        if not prepared_batches:
            # The eight staging vectors use control only without batch pools.
            total = _add(
                total,
                _mul(
                    capacity.invocations,
                    _mul(8, Self._control_spans(Self._scratch_bytes(capacity))),
                ),
            )
        # Each live completion preholds its original-mapping refusal carrier
        # and error reservation row. Cleanup-copy quota separately bounds all
        # cleanup-target reservation rows, including observers and first_copy.
        var completions = (
            capacity.retained_values if prepared_batches else records
        )
        var suffix = _add(capacity.cleanup_retained, 2)
        var errors = Self._control_spans(
            _mul(suffix, size_of[Reservation[Self.E]]())
        )
        var cleanups = Self._control_spans(
            _mul(suffix, size_of[Reservation[CleanupRecord[Error]]]())
        )
        total = _add(total, _mul(completions, _add(1, errors)))
        total = _add(total, _mul(capacity.cleanup_copies, cleanups))
        if not prepared_batches:
            # Compatibility completions hold their value and error cells in
            # the selected control authority rather than the payload pools.
            total = _add(total, _mul(completions, _add(1, suffix)))
            total = _add(total, _mul(capacity.cleanup_copies, suffix))
        return total

    @staticmethod
    def _control_spans(bytes: Int) raises MemoryError -> Int:
        var width = max(1, Self._base_slot())
        return _add(bytes // width, Int(bytes % width != 0))

    @staticmethod
    def _base_layout() -> MemoryLayout:
        comptime Error = RequestResolverError[Self.E]
        var layout = MemoryLayout.of[_IndexStorage[Self.Q, Self.A, Self.E]]()
        layout = layout.maximum(
            MemoryLayout.of[_IndexClaim[Self.Q, Self.A, Self.E]]()
        )
        layout = layout.maximum(MemoryLayout.of[_IndexState[Self.A, Self.E]]())
        layout = layout.maximum(
            MemoryLayout.of[_PendingEntry[Self.A, Self.E]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_DeferredState[SharedSlot[Self.A], Error]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_ObservationSource[Self.A, Self.E]]()
        )
        layout = layout.maximum(MemoryLayout.of[ErrorMapRefusal[Self.E]]())
        layout = layout.maximum(MemoryLayout.of[CleanupRecord[Error]]())
        layout = layout.maximum(
            MemoryLayout.of[_Position[Self.Q, Self.A, Self.E]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_Table[Self.Q, Self.A, Self.E]]()
        )
        layout = layout.maximum(MemoryLayout.of[_PublicationFailure[Self.E]]())
        layout = layout.maximum(MemoryLayout.of[_GroupSettlement]())
        return layout.maximum(
            MemoryLayout.of[_Publisher[Self.Q, Self.A, Self.E]]()
        )

    @staticmethod
    def _base_slot() -> Int:
        return Self._base_layout().size()

    @staticmethod
    def storage_bytes(
        capacity: PreparedResolverCapacity,
    ) raises MemoryError -> Int:
        return _partition_charge(
            PreparedMemory.storage_bytes(
                0, 0, max(CACHE_LINE_ALIGNMENT, Self._base_layout().alignment())
            ),
            Self._records(capacity),
            Self._base_slot(),
            max(CACHE_LINE_ALIGNMENT, Self._base_layout().alignment()),
        )

    @staticmethod
    def _batch_layout[
        R: HasMemory & HasMAXTaskProvider & Deinitable
    ]() -> MemoryLayout:
        comptime Error = RequestResolverError[Self.E]
        comptime Publishing = _PublishingLoader[Self.Q, Self.A, Self.E, R]
        comptime Native = RawEffectFiberOperation[
            NoneType, Error, _LoaderEnvironment, R.task_width
        ]
        comptime Queued = _RequestForkOperation[Error, R.task_width]
        var layout = Self._base_layout()
        layout = layout.maximum(
            MemoryLayout.of[
                _PendingFrame[_TakeRequestOperation[Publishing, Self.E], Error]
            ]()
        )
        layout = layout.maximum(MemoryLayout.of[_LoaderCell[Publishing]]())
        layout = layout.maximum(
            MemoryLayout.of[_ResourceCell[_Child[Native]]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[_ResourceCell[_Child[Queued]]]()
        )
        layout = layout.maximum(_request_fork_layout[Error, R.task_width]())
        comptime Wrapper = _TakeRequestOperation[Publishing, Self.E]
        comptime Recipe = Effect[NoneType, Error, _LoaderEnvironment]
        layout = layout.maximum(Recipe.pending_execution_layout[Wrapper]())
        layout = layout.maximum(
            Recipe.sync_recipe_layout[SharedSlot[_LoaderCell[Publishing]]]()
        )
        return layout.maximum(
            MemoryLayout.of[_RequestGroup[Self.Q, Self.A, Self.E, R]]()
        )

    @staticmethod
    def _batch_slot[R: HasMemory & HasMAXTaskProvider & Deinitable]() -> Int:
        return Self._batch_layout[R]().size()

    @staticmethod
    def _scratch_layout() -> MemoryLayout:
        comptime Entry = SharedSlot[_PendingEntry[Self.A, Self.E]]
        comptime Source = _ObservationSource[Self.A, Self.E]
        var layout = MemoryLayout.of[Optional[Entry]]()
        layout = layout.maximum(MemoryLayout.of[Optional[Self.Q]]())
        layout = layout.maximum(MemoryLayout.of[Bool]())
        layout = layout.maximum(
            MemoryLayout.of[Optional[Reservation[Source]]]()
        )
        layout = layout.maximum(
            MemoryLayout.of[
                Optional[RuntimeErrorMapTarget[RequestResolverError[Self.E]]]
            ]()
        )
        layout = layout.maximum(MemoryLayout.of[SharedSlot[_GroupSettlement]]())
        layout = layout.maximum(
            MemoryLayout.of[_BatchIdentity[Self.Q, Self.A, Self.E]]()
        )
        return layout.maximum(MemoryLayout.of[Int]())

    @staticmethod
    def _scratch_bytes(
        capacity: PreparedResolverCapacity,
    ) raises MemoryError -> Int:
        return _mul(capacity.requests_per_batch, Self._scratch_layout().size())

    @staticmethod
    def _result_bytes(
        capacity: PreparedResolverCapacity,
    ) raises MemoryError -> Int:
        return _mul(
            capacity.requests_per_batch,
            size_of[Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]](),
        )

    @staticmethod
    def storage_bytes_with_batches[
        R: HasMemory & HasMAXTaskProvider & Deinitable
    ](capacity: PreparedResolverCapacity) raises MemoryError -> Int:
        var control = _partition_charge(
            PreparedMemory.storage_bytes(
                0,
                0,
                max(CACHE_LINE_ALIGNMENT, Self._batch_layout[R]().alignment()),
            ),
            Self._records(capacity, prepared_batches=True),
            Self._batch_slot[R](),
            max(CACHE_LINE_ALIGNMENT, Self._batch_layout[R]().alignment()),
        )
        var values = _PreparedPools[Self.A, Self.E].storage_bytes(
            capacity.retained_values,
            capacity.cleanup_copies,
            capacity.cleanup_retained,
            capacity.invocations,
            Self._result_bytes(capacity),
            Self._scratch_bytes(capacity),
            MemoryLayout.of[
                Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]
            ]().alignment(),
            Self._scratch_layout().alignment(),
        )
        return _add(
            _add(control, values),
            _cancellation_bytes(
                _add(capacity.pending, capacity.invocations),
                capacity.child_cancellation_listeners,
            ),
        )

    @staticmethod
    def prepare(
        memory: PreparedMemory, capacity: PreparedResolverCapacity
    ) raises MemoryError -> Self:
        var total = Self.storage_bytes(capacity)
        var plan = MemoryPlan(
            total,
            backing=memory,
            alignment=max(
                CACHE_LINE_ALIGNMENT, Self._base_layout().alignment()
            ),
        )
        var region = plan.partition(
            Partition[_ResolverControlTag](
                Self._records(capacity),
                Self._base_slot(),
                max(CACHE_LINE_ALIGNMENT, Self._base_layout().alignment()),
            )
        )
        var control = region^._seal_backing()
        var state = control.reserve[_IndexStorage[Self.Q, Self.A, Self.E]]()
        return Self(
            unsafe_storage=state
            ^.initialize(
                _IndexStorage[Self.Q, Self.A, Self.E](control^, None, capacity)
            ).share()
        )

    @staticmethod
    def prepare_with_batches[
        R: HasMemory & HasMAXTaskProvider & Deinitable
    ](
        memory: PreparedMemory, capacity: PreparedResolverCapacity
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes_with_batches[R](capacity)
        var total = _partition_charge(
            PreparedMemory.storage_bytes(
                0,
                0,
                max(CACHE_LINE_ALIGNMENT, Self._batch_layout[R]().alignment()),
            ),
            Self._records(capacity, prepared_batches=True),
            Self._batch_slot[R](),
            max(CACHE_LINE_ALIGNMENT, Self._batch_layout[R]().alignment()),
        )
        var plan = MemoryPlan(
            total,
            backing=memory,
            alignment=max(
                CACHE_LINE_ALIGNMENT, Self._batch_layout[R]().alignment()
            ),
        )
        var region = plan.partition(
            Partition[_ResolverControlTag](
                Self._records(capacity, prepared_batches=True),
                Self._batch_slot[R](),
                max(CACHE_LINE_ALIGNMENT, Self._batch_layout[R]().alignment()),
            )
        )
        var control = region^._seal_backing()
        var pools = _PreparedPools[Self.A, Self.E](
            memory,
            capacity.retained_values,
            capacity.cleanup_copies,
            capacity.cleanup_retained,
            capacity.invocations,
            Self._result_bytes(capacity),
            Self._scratch_bytes(capacity),
            MemoryLayout.of[
                Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]
            ]().alignment(),
            Self._scratch_layout().alignment(),
        )
        var cancellations = _prepare_cancellations(
            memory,
            _add(capacity.pending, capacity.invocations),
            capacity.child_cancellation_listeners,
        )
        var state = control.reserve[_IndexStorage[Self.Q, Self.A, Self.E]]()
        return Self(
            unsafe_storage=state
            ^.initialize(
                _IndexStorage[Self.Q, Self.A, Self.E](
                    control^, pools^, capacity, cancellations^
                )
            ).share()
        )

    def _claim(self) raises MemoryError -> SharedErasedLease:
        var owner = self._storage.try_clone()
        var slot = self._storage.value().control.reserve[
            _IndexClaim[Self.Q, Self.A, Self.E]
        ]()
        var expected = Int64(0)
        if not self._storage._unsafe_mut_pointer()[].claimed.compare_exchange(
            expected, 1
        ):
            raise MemoryError(MemoryError.NoSlot)
        return (
            slot
            ^.initialize(_IndexClaim[Self.Q, Self.A, Self.E](owner^))
            .erase()
            .share()
        )
