"""R-backed idle snapshots; predicate callbacks run outside pool metadata gates."""
from std.sys import size_of
from ..core.lock import OwnedSpinLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory
from ..core.outcome import Outcome, FailureReason, Refusal
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotPool,
    Region,
    PhysicalPoolLease as PhysicalLease,
    _record,
    _data,
    _Gate,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from .lifecycle import _Entry
from .resource import Pool, _pool_memory_reason


@fieldwise_init
struct _IdleBorrow[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var eager: Optional[PhysicalLease[Self.T]]
    var lazy: Optional[SharedSlot[_Entry[Self.T, Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def matches[
        Predicate: def(Self.T) -> Bool
    ](self, predicate: Predicate) -> Bool:
        if case .some(lease) = self.eager:
            return predicate(lease.value())
        if case .some(lease) = self.lazy:
            if case .some(value) = lease.value().value:
                return predicate(value)
        return False


struct PreparedPoolSnapshot[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """One bounded inspection's physical entry owners, all admitted before callbacks.
    """

    var _entries: PreparedValues[_IdleBorrow[Self.T, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def __init__(
        out self, memory: PreparedMemory, capacity: Int
    ) raises MemoryError:
        self._entries = PreparedValues[_IdleBorrow[Self.T, Self.E]](
            memory, capacity
        )

    def capacity(self) -> Int:
        return self._entries.capacity()

    def clear(mut self):
        while case .some(var entry) = self._entries.pop():
            _ = entry^

    def inspect_growing[
        Predicate: def(Self.T) -> Bool
    ](
        mut self,
        pool: Pool[Self.T, Self.E],
        predicate: Predicate,
        memory: PreparedMemory,
    ) raises MemoryError -> Bool:
        # A concurrent return may enlarge the idle set between sizing and
        # capture. Retry only capacity preflight, before any predicate ran.
        while True:
            self._entries.reserve_capacity(memory, pool._idle_count())
            try:
                return self.inspect(pool, predicate)
            except error:
                if (
                    error.code == MemoryError.NoSlot
                    and error.requested > self.capacity()
                ):
                    continue
                raise error^

    def inspect[
        Predicate: def(Self.T) -> Bool
    ](
        mut self, pool: Pool[Self.T, Self.E], predicate: Predicate
    ) raises MemoryError -> Bool:
        self.clear()
        var state = pool._unsafe_state._unsafe_mut_pointer()
        state[].lock.lock()
        if state[].closing:
            state[].lock.unlock()
            raise MemoryError(MemoryError.Closed)
        var count = 0
        if case .some(resources) = state[].resources:
            var header = resources._unsafe_memory._unsafe_header
            var gate = _Gate(header)
            if header[].closed:
                _ = gate^
                state[].lock.unlock()
                raise MemoryError(MemoryError.Closed)
            for index in range(header[].capacity):
                if (
                    _record(header, index)[].owners == 0
                    and _record(header, index)[].initialized
                ):
                    count += 1
            _ = gate^
        if state[].lifecycle:
            var header = state[]._unsafe_inventory_header()
            var gate = _Gate(header)
            if header[].closed:
                _ = gate^
                state[].lock.unlock()
                raise MemoryError(MemoryError.Closed)
            var index = state[].idle_head
            while index != -1:
                count += 1
                index = (
                    _data(header, index)
                    .unsafe_bitcast[_Entry[Self.T, Self.E]]()[]
                    .next_idle
                )
            _ = gate^
        if count > self.capacity():
            state[].lock.unlock()
            raise MemoryError(
                MemoryError.NoSlot, requested=count, available=self.capacity()
            )
        try:
            if case .some(resources) = state[].resources:
                var header = resources._unsafe_memory._unsafe_header
                for index in range(header[].capacity):
                    var gate = _Gate(header)
                    var available = (
                        _record(header, index)[].owners == 0
                        and _record(header, index)[].initialized
                    )
                    _ = gate^
                    if available:
                        if len(self._entries) == self.capacity():
                            raise MemoryError(
                                MemoryError.NoSlot,
                                len(self._entries) + 1,
                                self.capacity(),
                            )
                        self._entries._unsafe_append_reserved(
                            _IdleBorrow[Self.T, Self.E](
                                resources._unsafe_checkout_index(index), None
                            )
                        )
            if state[].lifecycle:
                var header = state[]._unsafe_inventory_header()
                var index = state[].idle_head
                while index != -1:
                    var gate = _Gate(header)
                    if header[].closed:
                        _ = gate^
                        raise MemoryError(MemoryError.Closed)
                    var next_index = (
                        _data(header, index)
                        .unsafe_bitcast[_Entry[Self.T, Self.E]]()[]
                        .next_idle
                    )
                    _ = gate^
                    if case .some(owners) = state[].idle_owners:
                        if case .some(owner) = owners._unsafe_at(index):
                            self._entries._unsafe_append_reserved(
                                _IdleBorrow[Self.T, Self.E](
                                    None, owner.try_clone()
                                )
                            )
                    index = next_index
        except error:
            state[].lock.unlock()
            self.clear()
            _ = pool
            raise error^
        state[].lock.unlock()
        var found = False
        for index in range(len(self._entries)):
            if self._entries._unsafe_at(index).matches(predicate):
                found = True
                break
        self.clear()
        _ = pool
        return found


@fieldwise_init
struct _Inspection[
    T: Movable & Deinitable, E: Movable & Deinitable, Predicate: def(T) -> Bool
](Movable, UnsafeAuditedCapture):
    var pool: Pool[Self.T, Self.E]
    var snapshot: PreparedPoolSnapshot[Self.T, Self.E]
    var predicate: Self.Predicate
    var gate: OwnedSpinLock
    var busy: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Predicate]()


def _inspect[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Predicate: def(T) -> Bool,
](
    owner: SharedSlot[_Inspection[T, E, Predicate]],
    mut env: R,
) -> Outcome[
    Bool, FailureReason[E]
]:
    var state = owner._unsafe_mut_pointer()
    state[].gate.lock()
    if state[].busy:
        state[].gate.unlock()
        return Outcome[Bool, FailureReason[E]].failure(
            FailureReason[E].refused(Refusal(0, 0, 0, MemoryError.Busy))
        )
    state[].busy = True
    state[].gate.unlock()
    var result: Outcome[Bool, FailureReason[E]]
    try:
        result = Outcome[Bool, FailureReason[E]].success(
            state[].snapshot.inspect(state[].pool, state[].predicate)
        )
    except error:
        result = Outcome[Bool, FailureReason[E]].failure(
            _pool_memory_reason[E](error)
        )
    state[].gate.lock()
    state[].busy = False
    state[].gate.unlock()
    _ = owner
    return result^


def exists_idle_prepared[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Predicate: def(T) -> Bool,
    on_memory: def(MemoryError) thin -> E,
](
    pool: Pool[T, E],
    var snapshot: PreparedPoolSnapshot[T, E],
    var predicate: Predicate,
    mut construction: PreparedMemory,
) -> Effect[Bool, E, R]:
    """Reusable inspection; concurrent use of this single snapshot refuses Busy.
    """
    comptime State = _Inspection[T, E, Predicate]
    State.audit_capture()
    try:
        var slot = construction.reserve[State]()
        var selected = pool.try_clone()
        var state = (
            slot
            ^.initialize(
                State(selected^, snapshot^, predicate^, OwnedSpinLock(), False)
            ).share()
        )
        return Effect[Bool, E, R].leaf_reason[
            SharedSlot[State], _inspect[T, E, R, Predicate], on_memory
        ](state^, construction)
    except error:
        return Effect[Bool, E, R].refused(error^, on_memory)


struct PreparedPoolSnapshots[T: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Independent physical snapshot slots for simultaneous idle inspections."""

    var _slots: SlotPool[PreparedPoolSnapshot[Self.T, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    @staticmethod
    def storage_bytes(
        simultaneous: Int,
        entries_per_snapshot: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        """Snapshot inventory and entry payload; enclosing allocator padding is additional.
        """
        if simultaneous <= 0 or entries_per_snapshot <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var inventory = PreparedMemory.storage_bytes(
            simultaneous,
            size_of[PreparedPoolSnapshot[Self.T, Self.E]](),
            alignment,
        )
        var entries = _checked_mul(
            _checked_mul(simultaneous, entries_per_snapshot),
            size_of[_IdleBorrow[Self.T, Self.E]](),
        )
        return _checked_add(inventory, entries)

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var region: Region[Tag],
        memory: PreparedMemory,
        entries_per_snapshot: Int,
    ) raises MemoryError -> Self:
        if entries_per_snapshot <= 0:
            raise MemoryError(MemoryError.InvalidRange)

        def initialize(
            index: Int,
        ) raises MemoryError {
            memory, entries_per_snapshot
        } -> PreparedPoolSnapshot[Self.T, Self.E]:
            return PreparedPoolSnapshot[Self.T, Self.E](
                memory, entries_per_snapshot
            )

        return Self(
            slots=region
            ^.prepare_pool[PreparedPoolSnapshot[Self.T, Self.E]](initialize)
        )

    def __init__(
        out self, *, var slots: SlotPool[PreparedPoolSnapshot[Self.T, Self.E]]
    ):
        self._slots = slots^

    def try_clone(self) raises MemoryError -> Self:
        return Self(slots=self._slots.try_clone())

    def inspect[
        Predicate: def(Self.T) -> Bool
    ](
        self, pool: Pool[Self.T, Self.E], predicate: Predicate
    ) raises MemoryError -> Bool:
        var owner = self._slots.try_checkout()
        var snapshot = Pointer[
            PreparedPoolSnapshot[Self.T, Self.E], MutUnsafeUntrackedOrigin
        ](unsafe_from_address=owner.address())
        var result = snapshot[].inspect(pool, predicate)
        _ = owner^
        return result


@fieldwise_init
struct _PooledInspection[
    T: Movable & Deinitable, E: Movable & Deinitable, Predicate: def(T) -> Bool
](Movable, UnsafeAuditedCapture):
    var pool: Pool[Self.T, Self.E]
    var snapshots: PreparedPoolSnapshots[Self.T, Self.E]
    var predicate: Self.Predicate

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Predicate]()


def _inspect_pooled[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Predicate: def(T) -> Bool,
](
    capture: _PooledInspection[T, E, Predicate],
    mut env: R,
) -> Outcome[
    Bool, FailureReason[E]
]:
    try:
        return Outcome[Bool, FailureReason[E]].success(
            capture.snapshots.inspect(capture.pool, capture.predicate)
        )
    except error:
        return Outcome[Bool, FailureReason[E]].failure(
            _pool_memory_reason[E](error)
        )


def exists_idle_prepared[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Predicate: def(T) -> Bool,
    on_memory: def(MemoryError) thin -> E,
](
    pool: Pool[T, E],
    snapshots: PreparedPoolSnapshots[T, E],
    var predicate: Predicate,
    mut construction: PreparedMemory,
) -> Effect[Bool, E, R]:
    comptime Capture = _PooledInspection[T, E, Predicate]
    Capture.audit_capture()
    try:
        var capture = Capture(
            pool.try_clone(), snapshots.try_clone(), predicate^
        )
        return Effect[Bool, E, R].leaf_reason[
            Capture, _inspect_pooled[T, E, R, Predicate], on_memory
        ](capture^, construction)
    except error:
        return Effect[Bool, E, R].refused(error^, on_memory)


@fieldwise_init
struct _OrdinaryInspection[
    T: Movable & Deinitable, E: Movable & Deinitable, Predicate: def(T) -> Bool
](Movable, UnsafeAuditedCapture):
    var pool: Pool[Self.T, Self.E]
    var predicate: Self.Predicate

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Predicate]()


def _inspect_ordinary[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Predicate: def(T) -> Bool,
](
    capture: _OrdinaryInspection[T, E, Predicate],
    mut env: R,
) -> Outcome[
    Bool, FailureReason[E]
]:
    if capture.pool.is_closed():
        return Outcome[Bool, FailureReason[E]].failure(
            _pool_memory_reason[E](MemoryError(MemoryError.Closed))
        )
    try:
        var snapshot = PreparedPoolSnapshot[T, E](env.memory(), 0)
        return Outcome[Bool, FailureReason[E]].success(
            snapshot.inspect_growing(
                capture.pool, capture.predicate, env.memory()
            )
        )
    except error:
        return Outcome[Bool, FailureReason[E]].failure(
            _pool_memory_reason[E](error)
        )


def exists_idle[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    Predicate: def(T) -> Bool,
    on_memory: def(MemoryError) thin -> E,
](
    pool: Pool[T, E], var predicate: Predicate, mut construction: PreparedMemory
) -> Effect[Bool, E, R]:
    """Admit each independent inspection's complete snapshot from execution R.
    """
    comptime Capture = _OrdinaryInspection[T, E, Predicate]
    Capture.audit_capture()
    try:
        var capture = Capture(pool.try_clone(), predicate^)
        return Effect[Bool, E, R].leaf_reason[
            Capture, _inspect_ordinary[T, E, R, Predicate], on_memory
        ](capture^, construction)
    except error:
        return Effect[Bool, E, R].refused(error^, on_memory)
