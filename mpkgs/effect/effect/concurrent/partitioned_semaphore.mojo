"""A sorted move-only-key index over the shared weighted FIFO semaphore engine."""
from std.sys import size_of, align_of
from std.utils.lock import BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome
from ..memory.buffer import PreparedValues
from ..memory.layout import MemoryLayout
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    _checked_add,
    _checked_mul,
)
from .semaphore import (
    Semaphore,
    SemaphoreMemory,
    SemaphoreError,
    PositiveWeight,
    _error,
)
from .partitioned_types import (
    _PartitionEntry,
    _PartitionState,
    PartitionRefusal,
)
from .partitioned_retirement import _prune_idle_now, _close_now


struct PreparedPartitionedSemaphore[
    K: Movable & Deinitable,
    less: def(K, K) thin -> Bool,
](Movable, UnsafeAuditedCapture):
    """Keyed FIFO partitions in application-supplied physical storage.

    The ordering witness borrows keys and must define a strict total order. A
    key moves into the sorted index only after every fallible admission step.
    Partition refusal returns that same key. Existing keys share one FIFO;
    distinct keys use independent semaphore state and waiter regions.
    """

    var _unsafe_state: SharedSlot[_PartitionState[Self.K]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _PartitionState[Self.K].audit_capture()

    def __init__(
        out self, *, var unsafe_state: SharedSlot[_PartitionState[Self.K]]
    ):
        self._unsafe_state = unsafe_state^

    @staticmethod
    def state_layout() -> MemoryLayout:
        return MemoryLayout.of[_PartitionState[Self.K]]()

    @staticmethod
    def index_storage_bytes(partitions: Int) raises MemoryError -> Int:
        return _checked_mul(partitions, size_of[_PartitionEntry[Self.K]]())

    @staticmethod
    def index_alignment() -> Int:
        return align_of[_PartitionEntry[Self.K]]()

    @staticmethod
    def storage_bytes(
        partitions: Int,
        waiters_per_partition: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        """Backing bytes for state, both index buffers and prepared semaphores.

        The two buffers each require one allocation with index_alignment().
        Allocator rounding of buffer leases remains the selected R's policy.
        """
        if partitions < 0 or waiters_per_partition < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var state = PreparedMemory.storage_bytes(
            1, size_of[_PartitionState[Self.K]](), alignment
        )
        return _checked_add(
            state,
            _checked_add(
                _checked_mul(2, Self.index_storage_bytes(partitions)),
                SemaphoreMemory.storage_bytes(
                    partitions, waiters_per_partition, alignment
                ),
            ),
        )

    @staticmethod
    def prepare(
        state_memory: PreparedMemory,
        index_memory: PreparedMemory,
        var semaphores: SemaphoreMemory,
        capacity: PositiveWeight,
        partitions: Int,
    ) raises MemoryError -> Self:
        """Reserve one state and two fixed buffers; never grow on admission.

        semaphores must be prepared with the same capacity and at least the
        requested number of instances. Its own checkout refusal stays typed.
        """
        require_owned_capture[Self.K]()
        if semaphores._capacity.value() != capacity.value():
            raise MemoryError(MemoryError.InvalidRange)
        if partitions < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var reservation = state_memory.reserve[_PartitionState[Self.K]]()
        var entries = PreparedValues[_PartitionEntry[Self.K]](
            index_memory, partitions
        )
        var retirement = PreparedValues[_PartitionEntry[Self.K]](
            index_memory, partitions
        )
        var state = (
            reservation
            ^.initialize(
                _PartitionState[Self.K](
                    entries^, retirement^, semaphores^, capacity
                )
            ).share()
        )
        return Self(unsafe_state=state^)

    @staticmethod
    def new(
        memory: PreparedMemory, capacity: PositiveWeight
    ) raises MemoryError -> Self:
        """Start empty and fund each new partition and buffer from this root."""
        require_owned_capture[Self.K]()
        var retained = memory.try_clone()
        var reservation = memory.reserve[_PartitionState[Self.K]]()
        var state = (
            reservation
            ^.initialize(
                _PartitionState[Self.K](
                    PreparedValues[_PartitionEntry[Self.K]](),
                    PreparedValues[_PartitionEntry[Self.K]](),
                    None,
                    capacity,
                    retained^,
                )
            ).share()
        )
        return Self(unsafe_state=state^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._unsafe_state.try_clone())

    def capacity(self) -> Int:
        return self._unsafe_state.value().capacity.value()

    def partition_count(self) -> Int:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            return len(state[].entries)

    def prune_idle_now(self) raises MemoryError -> Int:
        return _prune_idle_now(self._unsafe_state)

    def close_now(self) raises MemoryError -> Bool:
        return _close_now(self._unsafe_state)

    def partition(
        self, var key: Self.K
    ) -> Outcome[Semaphore, PartitionRefusal[Self.K]]:
        # Keep unused key custody outside the gate so user retirement may
        # reenter the index after lookup or a refusal.
        var candidate: Optional[Self.K] = key^
        var selected: Optional[Semaphore] = None
        var failure: Optional[SemaphoreError] = None
        # Rollback may return a physical cell and notify application listeners.
        # Keep both semaphore owners outside the gate until that can occur.
        var fresh: Optional[Semaphore] = None
        var retained: Optional[Semaphore] = None
        # Replacement/old buffer custody stays visible until after gate exit.
        var replacement: Optional[
            PreparedValues[_PartitionEntry[Self.K]]
        ] = None
        var scratch: Optional[PreparedValues[_PartitionEntry[Self.K]]] = None
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            if state[].closed:
                failure = _error(SemaphoreError.closed)
            else:
                var position = 0
                while position < len(state[].entries):
                    if not Self.less(
                        state[].entries._unsafe_at(position).key,
                        candidate.value(),
                    ):
                        break
                    position += 1
                if position < len(state[].entries) and not Self.less(
                    candidate.value(), state[].entries._unsafe_at(position).key
                ):
                    try:
                        selected = (
                            state[]
                            .entries._unsafe_at(position)
                            .semaphore.try_clone()
                        )
                    except error:
                        failure = SemaphoreError(
                            SemaphoreError.memory_refused, error^
                        )
                elif (
                    len(state[].entries) == state[].entries.capacity()
                    and not state[].ordinary
                ):
                    failure = SemaphoreError(
                        SemaphoreError.memory_refused,
                        MemoryError(MemoryError.NoSlot),
                    )
                elif (
                    len(state[].entries) == state[].entries.capacity()
                    and not state[].retirement
                ):
                    failure = SemaphoreError(
                        SemaphoreError.memory_refused,
                        MemoryError(MemoryError.Busy),
                    )
                else:
                    try:
                        if state[].ordinary:
                            fresh = Semaphore.full(
                                state[].ordinary.value(), state[].capacity
                            )
                        else:
                            fresh = (
                                state[]
                                .semaphores.value()
                                .create(state[].capacity.value())
                            )
                        try:
                            retained = fresh.value().try_clone()
                        except memory_error:
                            raise SemaphoreError(
                                SemaphoreError.memory_refused, memory_error^
                            )
                        if len(state[].entries) == state[].entries.capacity():
                            try:
                                if not state[].retirement:
                                    raise MemoryError(MemoryError.Busy)
                                if len(state[].retirement.value()) != 0:
                                    raise MemoryError(MemoryError.InvalidLayout)
                                var old_capacity = state[].entries.capacity()
                                var next_capacity = _checked_mul(
                                    max(1, old_capacity), 2
                                )
                                replacement = PreparedValues[
                                    _PartitionEntry[Self.K]
                                ](state[].ordinary.value(), next_capacity)
                                scratch = PreparedValues[
                                    _PartitionEntry[Self.K]
                                ](state[].ordinary.value(), next_capacity)
                                # Both allocations are owned before moving any indexed key.
                                while case .some(
                                    var previous
                                ) = state[].entries.pop_front():
                                    replacement.value()._unsafe_append_reserved(
                                        previous^
                                    )
                                replacement = state[].replace_entries(
                                    replacement.take()
                                )
                                var previous_scratch = state[].retirement.take()
                                state[].retirement = scratch.take()
                                scratch = previous_scratch^
                            except memory_error:
                                raise SemaphoreError(
                                    SemaphoreError.memory_refused, memory_error^
                                )
                        # All failure checks precede moving the original key.
                        var entry = _PartitionEntry[Self.K](
                            candidate.take(), retained.take()
                        )
                        var length = len(state[].entries)
                        state[].entries._unsafe_append_reserved(entry^)
                        # Swap adjacent owned entries without copies or drops.
                        var pointer = state[].entries._unsafe_ptr()
                        for index in range(length, position, -1):
                            var right = pointer.unsafe_offset(
                                index
                            ).unsafe_take_pointee()
                            var left = pointer.unsafe_offset(
                                index - 1
                            ).unsafe_take_pointee()
                            pointer.unsafe_offset(index - 1).unsafe_write(
                                right^
                            )
                            pointer.unsafe_offset(index).unsafe_write(left^)
                        selected = fresh.take()
                    except error:
                        failure = error^
        _ = retained^
        _ = fresh^
        _ = replacement^
        _ = scratch^
        if selected:
            _ = candidate^
            _ = self._unsafe_state
            return Outcome[Semaphore, PartitionRefusal[Self.K]].success(
                selected.take()
            )
        _ = self._unsafe_state
        return Outcome[Semaphore, PartitionRefusal[Self.K]].failure(
            PartitionRefusal[Self.K](failure.take(), candidate.take())
        )
