"""Weighted FIFO permits retained in application-selected prepared storage.

The state and queued acquisition records are physically admitted. Polling is
cooperative through PendingOperation; a driver must poll after permit changes.
"""

from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.sys import size_of
from ..memory.layout import MemoryLayout
from ..memory.admission import BoundedFailureReason
from ..core.capture import UnsafeAuditedCapture
from ..core.computation import Effect, HasMemory
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    PreparedMemory,
    SharedSlot,
    SlotLease,
    SlotPool,
    Region,
    MemoryPlan,
    Partition,
    RegionKey,
    _checked_add,
    _checked_mul,
)
from ..core.outcome import (
    Defect,
    Outcome,
    Refusal,
    LibraryDefect,
    FailureReason,
    PrimaryOutcome,
)
from ..runtime.poll import PendingOperation, RunContext
from ..runtime.wake import _RunWake, _schedule_resume
from ..scope.acquisition import acquire_effect_in_scope
from ..scope.owner import ResourceValue
from ..scope.shared import SharedScope


@fieldwise_init
struct SemaphoreError(Copyable, Equatable, Movable, Writable):
    """Bounded semantic failure or the original physical admission refusal."""

    var code: Int
    var memory: Optional[MemoryError]

    comptime invalid_weight = 1
    comptime invalid_initial = 2
    comptime exceeds_capacity = 3
    comptime closed = 4
    comptime capacity_exceeded = 5
    comptime interrupted = 6
    comptime driver_lost = 7
    comptime memory_refused = 8
    comptime accounting_violation = 9
    comptime waiter_id_exhausted = 10
    comptime partition_key_consumed = 11
    comptime Memory = Self.memory_refused
    comptime InvalidInitialPermits = Self.invalid_initial
    comptime CapacityExceeded = Self.capacity_exceeded
    comptime RequestExceedsCapacity = Self.exceeds_capacity
    comptime WaiterIdExhausted = Self.waiter_id_exhausted
    comptime PermitAccountingViolation = Self.accounting_violation
    comptime PartitionKeyConsumed = Self.partition_key_consumed
    comptime Closed = Self.closed

    def write_to[W: Writer](self, mut writer: W):
        writer.write("SemaphoreError(", self.code)
        if case .some(error) = self.memory:
            writer.write(", ", error)
        writer.write(")")

    def __eq__(self, other: Self) -> Bool:
        if self.code != other.code or Bool(self.memory) != Bool(other.memory):
            return False
        if case .some(left) = self.memory:
            if case .some(right) = other.memory:
                return (
                    left.code == right.code
                    and left.requested == right.requested
                    and left.available == right.available
                    and left.resource == right.resource
                    and left.control == right.control
                    and left.key == right.key
                    and left.region == right.region
                )
        return True


def _error(code: Int) -> SemaphoreError:
    return SemaphoreError(code, None)


struct PositiveWeight(ImplicitlyCopyable):
    """A checked positive permit count; construction performs no allocation."""

    var _unsafe_value: Int

    def __init__(out self, value: Int) raises SemaphoreError:
        if value <= 0:
            raise _error(SemaphoreError.invalid_weight)
        self._unsafe_value = value

    def value(self) -> Int:
        return self._unsafe_value


comptime _WaitPointer = Pointer[_WaitRecord, MutUnsafeUntrackedOrigin]


@fieldwise_init
struct _WaitRecord(Movable):
    var weight: Int
    var previous: Optional[_WaitPointer]
    var next: Optional[_WaitPointer]
    var wake: Optional[_RunWake]
    var native: Optional[AnyCoroutine]


struct _State(Movable):
    var gate: BlockingSpinLock
    var capacity: Int
    var issued: Int
    var available: Int
    var closed: Bool
    var head: Optional[_WaitPointer]
    var tail: Optional[_WaitPointer]
    var waiters: Optional[PreparedMemory]

    def __init__(
        out self,
        capacity: Int,
        initial: Int,
        var waiters: Optional[PreparedMemory] = None,
    ):
        self.gate = BlockingSpinLock()
        self.capacity = capacity
        self.issued = initial
        self.available = initial
        self.closed = False
        self.head = None
        self.tail = None
        self.waiters = waiters^


comptime _StatePointer = Pointer[_State, MutUnsafeUntrackedOrigin]


struct _Guard[origin: ImmOrigin](Movable):
    var state: _StatePointer
    var owner: ImmPointer[SharedSlot[_State], Self.origin]
    var token: Int

    def __init__(
        out self,
        state: _StatePointer,
        owner: ImmPointer[SharedSlot[_State], Self.origin],
    ):
        self.state = state
        self.owner = owner
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        state[].gate.lock(self.token)

    def __deinit__(deinit self):
        _ = self.state[].gate.unlock(self.token)
        _ = self.owner[]._unsafe_index


def _unlink[
    origin: MutOrigin
](state: _StatePointer, waiter: Pointer[_WaitRecord, origin]):
    # SAFETY: the state lock is held; the acquisition owns the initialized
    # waiter until after unlink. Neighbors are owned by other queued acquisitions.
    if case .some(previous) = waiter[].previous:
        previous[].next = waiter[].next
    else:
        state[].head = waiter[].next
    if case .some(next_waiter) = waiter[].next:
        next_waiter[].previous = waiter[].previous
    else:
        state[].tail = waiter[].previous
    waiter[].previous = None
    waiter[].next = None


comptime _NOTIFY_BATCH = 16


def _collect_waiters(
    state: _StatePointer,
    mut wakes: Array[Optional[_RunWake], _NOTIFY_BATCH],
    mut natives: Array[Optional[AnyCoroutine], _NOTIFY_BATCH],
    limit: Int,
) -> Tuple[Int, Bool]:
    """Caller holds state[].gate. Extract up to `limit` armed waiters."""
    var closed = state[].closed
    var budget = state[].available
    var count = 0
    var current = state[].head
    while current:
        var pointer: _WaitPointer = current.value()
        if not closed:
            if pointer[].weight > budget:
                return count, False
            budget -= pointer[].weight
        var has_wake = Bool(pointer[].wake)
        var has_native = Bool(pointer[].native)
        if has_wake or has_native:
            if count == limit:
                return count, True
            if has_wake:
                wakes[count] = pointer[].wake.take()
            if has_native:
                natives[count] = pointer[].native
                pointer[].native = None
            count += 1
        current = pointer[].next
    return count, False


def _dispatch_waiters(
    mut wakes: Array[Optional[_RunWake], _NOTIFY_BATCH],
    mut natives: Array[Optional[AnyCoroutine], _NOTIFY_BATCH],
    count: Int,
):
    for index in range(count):
        if wakes[index]:
            var ready = wakes[index].take()
            ready.notify()
            _ = ready^
        if natives[index]:
            var handle = natives[index].take()
            _schedule_resume(handle)


def _notify_and_unlock[
    origin: ImmOrigin
](state: _StatePointer, var lock: _Guard[origin]):
    """Wake satisfiable prefix (or all waiters if closed) outside the gate."""
    var owner = lock.owner
    if not state[].head:
        _ = lock^
        return
    var closed = state[].closed
    var remaining = state[].available
    var limit = _NOTIFY_BATCH if closed else min(_NOTIFY_BATCH, remaining)
    if limit <= 0:
        _ = lock^
        return
    var wakes = Array[Optional[_RunWake], _NOTIFY_BATCH]()
    var natives = Array[Optional[AnyCoroutine], _NOTIFY_BATCH]()
    var count, more = _collect_waiters(state, wakes, natives, limit)
    _ = lock^
    _dispatch_waiters(wakes, natives, count)
    if not closed:
        remaining -= count
    while more:
        var next_lock = _Guard(state, owner)
        closed = state[].closed
        limit = _NOTIFY_BATCH if closed else min(_NOTIFY_BATCH, remaining)
        if limit <= 0 or not state[].head:
            _ = next_lock^
            return
        count, more = _collect_waiters(state, wakes, natives, limit)
        _ = next_lock^
        _dispatch_waiters(wakes, natives, count)
        if not closed:
            remaining -= count


struct _SemaphoreStateRegion:
    pass


struct _SemaphoreWaitersRegion:
    pass


struct PreparedSemaphore(Movable, UnsafeAuditedCapture):
    """Retain a weighted FIFO semaphore without allocating during admission."""

    var _unsafe_state: SharedSlot[_State]
    var _waiters: Optional[PreparedMemory]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The state slot is owned. Its intrusive links refer only to queued
        # operations, which unlink their records before retiring them.
        pass

    @staticmethod
    def storage_bytes(waiters: Int) raises MemoryError -> Int:
        """State and waiter payload bytes, excluding slab metadata and padding.
        """
        if waiters < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        comptime state_bytes = size_of[_State]()
        comptime waiter_bytes = size_of[_WaitRecord]()
        if waiters > (Int.max - state_bytes) // waiter_bytes:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        return state_bytes + waiters * waiter_bytes

    def __init__(
        out self,
        memory: PreparedMemory,
        capacity: PositiveWeight,
        initially_available: Int,
    ) raises SemaphoreError:
        self._waiters = None
        if initially_available < 0 or initially_available > capacity.value():
            raise _error(SemaphoreError.invalid_initial)
        try:
            self._unsafe_state = (
                memory.reserve[_State]()
                .initialize(_State(capacity.value(), initially_available))
                .share()
            )
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State],
        var waiters: Optional[PreparedMemory] = None,
    ):
        self._unsafe_state = unsafe_state^
        self._waiters = waiters^

    def try_clone(self) raises MemoryError -> Self:
        """Retain this semaphore's actual admitted state without allocation."""
        var waiters: Optional[PreparedMemory] = None
        if case .some(ref selected) = self._waiters:
            waiters = selected.try_clone()
        return Self(
            unsafe_state=self._unsafe_state.try_clone(), waiters=waiters^
        )

    @staticmethod
    def preparation_bytes(
        waiters: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        return _checked_add(
            PreparedMemory.storage_bytes(0, 0, alignment),
            _checked_add(
                PreparedMemory.storage_bytes(1, size_of[_State](), alignment),
                PreparedMemory.storage_bytes(
                    waiters, size_of[_WaitRecord](), alignment
                ),
            ),
        )

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        capacity: PositiveWeight,
        initially_available: Int,
        waiters: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises SemaphoreError -> Self:
        """Provision the complete fixed waiter inventory from actual R backing.
        """
        if initially_available < 0 or initially_available > capacity.value():
            raise _error(SemaphoreError.invalid_initial)
        try:
            var plan = MemoryPlan(
                Self.preparation_bytes(waiters, alignment),
                backing=memory,
                alignment=alignment,
            )
            var state = plan.partition(
                Partition[_SemaphoreStateRegion](
                    1, size_of[_State](), alignment
                )
            )
            var records = plan.partition(
                Partition[_SemaphoreWaitersRegion](
                    waiters, size_of[_WaitRecord](), alignment
                )
            )
            var selected = records.select(
                RegionKey[_SemaphoreWaitersRegion]()
            ).try_clone()
            var owner = (
                state.select(RegionKey[_SemaphoreStateRegion]())
                .reserve[_State]()
                .initialize(_State(capacity.value(), initially_available))
                .share()
            )
            var result = Self(unsafe_state=owner^, waiters=selected^)
            _ = plan^.seal()
            return result^
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)

    def acquire(
        self, count: PositiveWeight
    ) raises SemaphoreError -> PreparedSemaphoreAcquire:
        if not self._waiters:
            raise SemaphoreError(
                SemaphoreError.memory_refused,
                MemoryError(MemoryError.MissingRuntimeStorage),
            )
        return self.acquire(count, self._waiters.value())

    def capacity(self) -> Int:
        return self._unsafe_state.value().capacity

    def is_idle_indexed(self) -> Bool:
        """True only for an unaliased, fully returned indexed generation.

        The index owner must exclude new lookups through removal. Accepted
        acquisitions, issued permits and retained semaphore handles all own
        this same state and therefore prevent pruning.
        """
        if not self._unsafe_state.is_unique():
            return False
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        var idle = state[].available == state[].capacity and not state[].head
        _ = lock^
        return idle

    def available_now(self) -> Int:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        var available = state[].available
        _ = lock
        return available

    def add_permits_now(self, count: PositiveWeight) raises SemaphoreError:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        if state[].closed:
            raise _error(SemaphoreError.closed)
        if count.value() > state[].capacity - state[].issued:
            raise _error(SemaphoreError.capacity_exceeded)
        state[].issued += count.value()
        state[].available += count.value()
        _notify_and_unlock(state, lock^)

    def close_now(self) -> Bool:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=self._unsafe_state).as_imm())
        var first = not state[].closed
        state[].closed = True
        if first:
            _notify_and_unlock(state, lock^)
        else:
            _ = lock^
        return first

    def try_acquire_now(
        self, count: PositiveWeight
    ) raises SemaphoreError -> Optional[PreparedSemaphorePermit]:
        if count.value() > self.capacity():
            raise _error(SemaphoreError.exceeds_capacity)
        var owner: SharedSlot[_State]
        try:
            owner = self._unsafe_state.try_clone()
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)
        var state = owner._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=owner).as_imm())
        if state[].closed:
            raise _error(SemaphoreError.closed)
        if state[].head or state[].available < count.value():
            return None
        state[].available -= count.value()
        _ = lock
        return PreparedSemaphorePermit(
            unsafe_state=owner^, unsafe_weight=count.value()
        )

    def acquire(
        self, count: PositiveWeight, waiters: PreparedMemory
    ) raises SemaphoreError -> PreparedSemaphoreAcquire:
        """Retain state and admit a queue record only when immediate grant fails.

        The waiter region comes from the application's memory authority. No
        business factory or global allocator runs on this admission path.
        """
        if count.value() > self.capacity():
            raise _error(SemaphoreError.exceeds_capacity)
        var owner: SharedSlot[_State]
        try:
            owner = self._unsafe_state.try_clone()
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)
        var state = owner._unsafe_mut_pointer()
        var lock = _Guard(state, Pointer(to=owner).as_imm())
        if state[].closed:
            raise _error(SemaphoreError.closed)
        if not state[].head and state[].available >= count.value():
            state[].available -= count.value()
            _ = lock
            return PreparedSemaphoreAcquire(
                unsafe_state=owner^,
                unsafe_record=None,
                unsafe_weight=count.value(),
                unsafe_granted=True,
            )
        var record: SlotLease[_WaitRecord]
        try:
            record = waiters.reserve[_WaitRecord]().initialize(
                _WaitRecord(count.value(), state[].tail, None, None, None)
            )
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)
        # SAFETY: record owns this stable address until cancellation or grant
        # removes it under the same state lock, before record retirement.
        var pointer = _WaitPointer(unsafe_from_address=record.address())
        if case .some(tail) = state[].tail:
            tail[].next = pointer
        else:
            state[].head = pointer
        state[].tail = pointer
        _ = lock
        return PreparedSemaphoreAcquire(
            unsafe_state=owner^,
            unsafe_record=record^,
            unsafe_weight=count.value(),
            unsafe_granted=False,
        )


struct PreparedSemaphorePermit(Movable, UnsafeAuditedCapture):
    """Move-only permit. Explicit release or destruction returns weight once."""

    var _unsafe_state: Optional[SharedSlot[_State]]
    var _unsafe_weight: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        PreparedSemaphore.audit_capture()

    def __init__(
        out self, *, var unsafe_state: SharedSlot[_State], unsafe_weight: Int
    ):
        self._unsafe_state = unsafe_state^
        self._unsafe_weight = unsafe_weight

    def release_now(mut self) raises SemaphoreError -> Bool:
        if not self._unsafe_state:
            return False
        var state = self._unsafe_state.value()._unsafe_mut_pointer()
        var lock = _Guard(
            state, Pointer(to=self._unsafe_state.value()).as_imm()
        )
        if self._unsafe_weight > state[].issued - state[].available:
            raise _error(SemaphoreError.accounting_violation)
        state[].available += self._unsafe_weight
        _notify_and_unlock(state, lock^)
        self._unsafe_state = None
        return True

    def __deinit__(deinit self):
        if self._unsafe_state:
            var owner = self._unsafe_state.take()
            var state = owner._unsafe_mut_pointer()
            var lock = _Guard(state, Pointer(to=owner).as_imm())
            # Safe API ownership preserves this invariant; corruption must not
            # overflow counters or crash the destructor.
            if self._unsafe_weight <= state[].issued - state[].available:
                state[].available += self._unsafe_weight
                _notify_and_unlock(state, lock^)
            else:
                _ = lock^
            # The raw pointer carries no origin; retain the real owner through
            # the final counter update and unlock, including last-owner drop.
            _ = owner


struct PreparedSemaphoreAcquire(PendingOperation, UnsafeAuditedCapture):
    """Physically admitted FIFO waiter; dropping unlinks or refunds its grant.
    """

    comptime A = PreparedSemaphorePermit
    comptime E = SemaphoreError
    var _unsafe_state: Optional[SharedSlot[_State]]
    var _unsafe_record: Optional[SlotLease[_WaitRecord]]
    var _unsafe_weight: Int
    var _unsafe_granted: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        PreparedSemaphore.audit_capture()
        # This operation owns its queue record through unlink and release.

    var _unsafe_interrupted: Bool

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State],
        var unsafe_record: Optional[SlotLease[_WaitRecord]],
        unsafe_weight: Int,
        unsafe_granted: Bool,
    ):
        self._unsafe_state = unsafe_state^
        self._unsafe_record = unsafe_record^
        self._unsafe_weight = unsafe_weight
        self._unsafe_granted = unsafe_granted
        self._unsafe_interrupted = False

    def _cancel(mut self):
        if not self._unsafe_state:
            return
        var state = self._unsafe_state.value()._unsafe_mut_pointer()
        var lock = _Guard(
            state, Pointer(to=self._unsafe_state.value()).as_imm()
        )
        if self._unsafe_record:
            var pointer = Pointer(to=self._unsafe_record.value().value())
            _unlink(state, pointer)
        elif self._unsafe_granted:
            state[].available += self._unsafe_weight
        self._unsafe_granted = False
        _notify_and_unlock(state, lock^)
        self._unsafe_record = None
        self._unsafe_state = None

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self._unsafe_state:
            return None
        if context.interrupted() or self._unsafe_interrupted:
            self._cancel()
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        if not self._unsafe_granted:
            var state = self._unsafe_state.value()._unsafe_mut_pointer()
            var lock = _Guard(
                state, Pointer(to=self._unsafe_state.value()).as_imm()
            )
            if state[].closed:
                _ = lock^
                self._cancel()
                return Outcome[Self.A, Self.E].failure(
                    _error(SemaphoreError.closed)
                )
            var pointer = Pointer(to=self._unsafe_record.value().value())
            if (
                not state[].head
                or Int(state[].head.value()) != Int(pointer)
                or state[].available < self._unsafe_weight
            ):
                try:
                    context._arm_wake(self._unsafe_record.value().value().wake)
                except error:
                    _ = lock^
                    self._cancel()
                    return Outcome[Self.A, Self.E].failure(
                        SemaphoreError(SemaphoreError.memory_refused, error^)
                    )
                _ = lock^
                return None
            _unlink(state, pointer)
            state[].available -= self._unsafe_weight
            self._unsafe_granted = True
            _notify_and_unlock(state, lock^)
        self._unsafe_record = None
        var owner = self._unsafe_state.take()
        self._unsafe_granted = False
        return Outcome[Self.A, Self.E].success(
            PreparedSemaphorePermit(
                unsafe_state=owner^, unsafe_weight=self._unsafe_weight
            )
        )

    def request_interrupt(mut self):
        self._unsafe_interrupted = True

    def with_context(deinit self) -> _AcquireEffect:
        """Preserve this admitted waiter and select the Effect failure channels.
        """
        return _AcquireEffect(self^)

    def _register_native(mut self, handle: AnyCoroutine):
        if not self._unsafe_state or not self._unsafe_record:
            _schedule_resume(handle)
            return
        var state = self._unsafe_state.value()._unsafe_mut_pointer()
        var record = Pointer[_WaitRecord, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._unsafe_record.value().address()
        )
        var ready: Bool
        with BlockingScopedLock(state[].gate):
            ready = (
                state[].closed
                or self._unsafe_interrupted
                or (
                    state[].head
                    and Int(state[].head.value()) == Int(record)
                    and state[].available >= self._unsafe_weight
                )
            )
            if not ready:
                record[].native = handle
        _ = self._unsafe_record
        _ = self._unsafe_state
        if ready:
            _schedule_resume(handle)

    @inline(.always)
    def __await__(mut self) -> Optional[Outcome[Self.A, Self.E]]:
        var context = RunContext()
        while self._unsafe_state:
            var ready = self.poll(context)
            if ready:
                return ready^

            @inline(.always)
            def register(handle: AnyCoroutine) {mut self}:
                self._register_native(handle)

            _suspend_async(register)
        return None

    def cancelled(self) -> SemaphoreError:
        return _error(SemaphoreError.interrupted)

    def driver_lost(self) -> SemaphoreError:
        return _error(SemaphoreError.driver_lost)

    def __deinit__(deinit self):
        if self._unsafe_state:
            var owner = self._unsafe_state.take()
            var state = owner._unsafe_mut_pointer()
            var lock = _Guard(state, Pointer(to=owner).as_imm())
            if self._unsafe_record:
                var pointer = Pointer(to=self._unsafe_record.value().value())
                _unlink(state, pointer)
            elif self._unsafe_granted:
                state[].available += self._unsafe_weight
            _notify_and_unlock(state, lock^)
            _ = self._unsafe_record
            _ = owner


trait HasSemaphore(HasMemory):
    """Resolve weighted state and waiter storage from the executing R."""

    def semaphore(ref self) -> ref[self] PreparedSemaphore:
        ...

    def semaphore_waiters(ref self) -> ref[self] PreparedMemory:
        ...


def _memory_error(error: MemoryError) -> SemaphoreError:
    return SemaphoreError(SemaphoreError.memory_refused, error.copy())


comptime _AcquireFailure = BoundedFailureReason[SemaphoreError, 0]


def _acquire_failure(var error: SemaphoreError) -> _AcquireFailure:
    if error.code == SemaphoreError.memory_refused:
        if case .some(refused) = error.memory:
            return _AcquireFailure.refused(
                Refusal(refused.requested, refused.available, 0, refused.code)
            )
    if error.code == SemaphoreError.interrupted:
        return _AcquireFailure.interrupted()
    if error.code == SemaphoreError.driver_lost:
        return _AcquireFailure.defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )
    return _AcquireFailure.expected(error^)


struct _AcquireEffect(PendingOperation, UnsafeAuditedCapture):
    comptime A = PreparedSemaphorePermit
    comptime E = _AcquireFailure

    var _acquisition: Optional[PreparedSemaphoreAcquire]
    var _failure: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        PreparedSemaphoreAcquire.audit_capture()
        # Initial failure is limited to scalar SemaphoreError metadata.

    def __init__(out self, var acquisition: PreparedSemaphoreAcquire):
        self._acquisition = acquisition^
        self._failure = None

    def __init__(out self, var failure: Self.E):
        self._acquisition = None
        self._failure = failure^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._failure:
            return Outcome[Self.A, Self.E].failure(self._failure.take())
        if case .some(ref acquisition) = self._acquisition:
            var outcome = acquisition.poll(context)
            if outcome:
                var completed = outcome.take()
                try:
                    return Outcome[Self.A, Self.E].success(completed^.take())
                except error:
                    return Outcome[Self.A, Self.E].failure(
                        _acquire_failure(error^)
                    )
        return None

    def cancelled(self) -> Self.E:
        return _AcquireFailure.interrupted()

    def request_interrupt(mut self):
        if case .some(ref acquisition) = self._acquisition:
            acquisition.request_interrupt()

    def driver_lost(self) -> Self.E:
        return _AcquireFailure.defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


def _select_semaphore[
    R: HasSemaphore
](weight: PositiveWeight, mut environment: R) -> _AcquireEffect:
    try:
        return _AcquireEffect(
            environment.semaphore().acquire(
                weight, environment.semaphore_waiters()
            )
        )
    except error:
        return _AcquireEffect(_acquire_failure(error^))


def acquire_permit[
    R: HasSemaphore
](weight: PositiveWeight, mut construction: PreparedMemory) -> Effect[
    PreparedSemaphorePermit, SemaphoreError, R
]:
    """Acquire lazily through the application semaphore and waiter region."""
    return Effect[PreparedSemaphorePermit, SemaphoreError, R].pending_bounded[
        PositiveWeight, _AcquireEffect, 0, _select_semaphore[R], _memory_error
    ](weight, construction)


struct Semaphore(Movable, UnsafeAuditedCapture):
    """Ordinary or preprovisioned semaphore using the same weighted FIFO engine.

    Ordinary construction retains the application's selected allocation for
    per-request waiter admission. No executor or polling interval is selected.
    """

    var _engine: PreparedSemaphore

    @staticmethod
    @inline(.always)
    def audit_capture():
        PreparedSemaphore.audit_capture()

    def __init__(out self, *, var unsafe_engine: PreparedSemaphore):
        self._engine = unsafe_engine^

    @staticmethod
    def new(
        memory: PreparedMemory,
        capacity: PositiveWeight,
        initially_available: Int,
    ) raises SemaphoreError -> Self:
        # Retain waiter authority before allocating the initialized state. A
        # retention refusal must not retire a newly allocated state inside a
        # caller's index gate, where physical-return listeners could reenter.
        var waiters: PreparedMemory
        try:
            waiters = memory.try_clone()
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)
        var engine = PreparedSemaphore(memory, capacity, initially_available)
        engine._waiters = waiters^
        return Self(unsafe_engine=engine^)

    @staticmethod
    def full(
        memory: PreparedMemory, capacity: PositiveWeight
    ) raises SemaphoreError -> Self:
        return Self.new(memory, capacity, capacity.value())

    @staticmethod
    def new_with_memory(
        initially_available: Int, memory: SemaphoreMemory
    ) raises SemaphoreError -> Self:
        return memory.create(initially_available)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_engine=self._engine.try_clone())

    def capacity(self) -> Int:
        return self._engine.capacity()

    def is_idle_indexed(self) -> Bool:
        """Support keyed-index retirement with the underlying owner check."""
        return self._engine.is_idle_indexed()

    def available_now(self) -> Int:
        return self._engine.available_now()

    def close_now(self) -> Bool:
        return self._engine.close_now()

    def try_acquire_now(
        self, count: PositiveWeight
    ) raises SemaphoreError -> Optional[PreparedSemaphorePermit]:
        return self._engine.try_acquire_now(count)

    @staticmethod
    def make[
        R: HasMemory
    ](
        capacity: PositiveWeight,
        initially_available: Int,
        mut construction: PreparedMemory,
    ) -> Effect[Self, SemaphoreError, R]:
        return Effect[Self, SemaphoreError, R].leaf[
            _SemaphoreInitial, _make_semaphore[R], _memory_error
        ](_SemaphoreInitial(capacity, initially_available), construction)

    def available[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[Int, SemaphoreError, R]:
        try:
            var captured = self.try_clone()
            return Effect[Int, SemaphoreError, R].leaf[
                Self, _available_semaphore[R], _memory_error
            ](captured^, construction)
        except error:
            return Effect[Int, SemaphoreError, R].refused(error^, _memory_error)

    def add_permits[
        R: HasMemory
    ](self, count: PositiveWeight, mut construction: PreparedMemory) -> Effect[
        NoneType, SemaphoreError, R
    ]:
        try:
            var captured = _SemaphoreRequest(self.try_clone(), count)
            return Effect[NoneType, SemaphoreError, R].leaf[
                _SemaphoreRequest, _add_semaphore[R], _memory_error
            ](captured^, construction)
        except error:
            return Effect[NoneType, SemaphoreError, R].refused(
                error^, _memory_error
            )

    def try_acquire[
        R: HasMemory
    ](self, count: PositiveWeight, mut construction: PreparedMemory) -> Effect[
        Optional[PreparedSemaphorePermit], SemaphoreError, R
    ]:
        try:
            var captured = _SemaphoreRequest(self.try_clone(), count)
            return Effect[
                Optional[PreparedSemaphorePermit], SemaphoreError, R
            ].leaf[_SemaphoreRequest, _try_semaphore[R], _memory_error](
                captured^, construction
            )
        except error:
            return Effect[
                Optional[PreparedSemaphorePermit], SemaphoreError, R
            ].refused(error^, _memory_error)

    def acquire[
        R: HasMemory
    ](self, count: PositiveWeight, mut construction: PreparedMemory) -> Effect[
        PreparedSemaphorePermit, SemaphoreError, R
    ]:
        try:
            var captured = _SemaphoreRequest(self.try_clone(), count)
            return Effect[
                PreparedSemaphorePermit, SemaphoreError, R
            ].pending_bounded[
                _SemaphoreRequest,
                _AcquireEffect,
                0,
                _wait_semaphore[R],
                _memory_error,
            ](
                captured^, construction
            )
        except error:
            return Effect[PreparedSemaphorePermit, SemaphoreError, R].refused(
                error^, _memory_error
            )

    def close[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        Bool, SemaphoreError, R
    ]:
        try:
            var captured = self.try_clone()
            return Effect[Bool, SemaphoreError, R].leaf[
                Self, _close_semaphore[R], _memory_error
            ](captured^, construction)
        except error:
            return Effect[Bool, SemaphoreError, R].refused(
                error^, _memory_error
            )

    def acquire_scoped[
        R: HasMemory
    ](
        self,
        scope: SharedScope[SemaphoreError],
        count: PositiveWeight,
        mut construction: PreparedMemory,
    ) -> Effect[ResourceValue[PreparedSemaphorePermit], SemaphoreError, R]:
        var acquisition = self.acquire[R](count, construction)
        return acquire_effect_in_scope[
            NoneType,
            PreparedSemaphorePermit,
            SemaphoreError,
            R,
            _ReleasePermit,
            _release_permit,
            _memory_error,
        ](acquisition^, None, scope, construction)


@fieldwise_init
struct _SemaphoreInitial(ImplicitlyCopyable):
    var capacity: PositiveWeight
    var initial: Int


@fieldwise_init
struct _SemaphoreRequest(Movable):
    var semaphore: Semaphore
    var count: PositiveWeight


def _make_semaphore[
    R: HasMemory
](description: _SemaphoreInitial, mut environment: R) -> Outcome[
    Semaphore, SemaphoreError
]:
    try:
        return Outcome[Semaphore, SemaphoreError].success(
            Semaphore.new(
                environment.memory(), description.capacity, description.initial
            )
        )
    except error:
        return Outcome[Semaphore, SemaphoreError].failure(error^)


def _available_semaphore[
    R: HasMemory
](selected: Semaphore, mut environment: R) -> Outcome[Int, SemaphoreError]:
    return Outcome[Int, SemaphoreError].success(selected.available_now())


def _add_semaphore[
    R: HasMemory
](selected: _SemaphoreRequest, mut environment: R) -> Outcome[
    NoneType, SemaphoreError
]:
    try:
        selected.semaphore._engine.add_permits_now(selected.count)
        return Outcome[NoneType, SemaphoreError].success(None)
    except error:
        return Outcome[NoneType, SemaphoreError].failure(error^)


def _try_semaphore[
    R: HasMemory
](selected: _SemaphoreRequest, mut environment: R) -> Outcome[
    Optional[PreparedSemaphorePermit], SemaphoreError
]:
    try:
        return Outcome[
            Optional[PreparedSemaphorePermit], SemaphoreError
        ].success(selected.semaphore.try_acquire_now(selected.count))
    except error:
        return Outcome[
            Optional[PreparedSemaphorePermit], SemaphoreError
        ].failure(error^)


def _wait_semaphore[
    R: HasMemory
](selected: _SemaphoreRequest, mut environment: R) -> _AcquireEffect:
    try:
        return _AcquireEffect(
            selected.semaphore._engine.acquire(selected.count)
        )
    except error:
        return _AcquireEffect(_acquire_failure(error^))


def _close_semaphore[
    R: HasMemory
](selected: Semaphore, mut environment: R) -> Outcome[Bool, SemaphoreError]:
    return Outcome[Bool, SemaphoreError].success(selected.close_now())


comptime SemaphorePermit = PreparedSemaphorePermit
comptime PreparedSemaphoreError = SemaphoreError


struct SemaphoreMemory(Movable, UnsafeAuditedCapture):
    """Finite fresh semaphore instances, each with independent prepared waiters.
    """

    var _instances: SlotPool[_State]
    var _recipes: PreparedMemory
    var _capacity: PositiveWeight

    @staticmethod
    def instance_layout() -> MemoryLayout:
        return MemoryLayout.of[_State]()

    @staticmethod
    def queue_storage_bytes(
        waiters: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        return _checked_add(
            PreparedMemory.storage_bytes(0, 0, alignment),
            PreparedMemory.storage_bytes(
                waiters, size_of[_WaitRecord](), alignment
            ),
        )

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Each initialized instance owns its queue region; physical state
        # checkout remains held by every semaphore, acquisition and permit.
        pass

    def __init__(
        out self,
        *,
        var unsafe_instances: SlotPool[_State],
        var recipes: PreparedMemory,
        capacity: PositiveWeight,
    ):
        self._instances = unsafe_instances^
        self._recipes = recipes^
        self._capacity = capacity

    @staticmethod
    def storage_bytes(
        instances: Int, waiters: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        var queue = Self.queue_storage_bytes(waiters, alignment)
        return _checked_add(
            PreparedMemory.storage_bytes(
                instances, size_of[_State](), alignment
            ),
            _checked_mul(instances, queue),
        )

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var instances: Region[Tag],
        backing: PreparedMemory,
        capacity: PositiveWeight,
        waiters: Int,
        recipes: PreparedMemory,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises SemaphoreError -> Self:
        try:
            var retained = recipes.try_clone()
            var queue_bytes = _checked_add(
                PreparedMemory.storage_bytes(0, 0, alignment),
                PreparedMemory.storage_bytes(
                    waiters, size_of[_WaitRecord](), alignment
                ),
            )

            def initialize(
                index: Int,
            ) raises MemoryError {
                imm backing,
                imm capacity,
                imm waiters,
                imm alignment,
                imm queue_bytes,
            } -> _State:
                var plan = MemoryPlan(
                    queue_bytes, backing=backing, alignment=alignment
                )
                var rows = plan.partition(
                    Partition[_SemaphoreWaitersRegion](
                        waiters, size_of[_WaitRecord](), alignment
                    )
                )
                var memory = rows.select(
                    RegionKey[_SemaphoreWaitersRegion]()
                ).try_clone()
                _ = plan^.seal()
                return _State(capacity.value(), capacity.value(), memory^)

            var pool = instances^.prepare_pool[_State](initialize)
            return Self(
                unsafe_instances=pool^, recipes=retained^, capacity=capacity
            )
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_instances=self._instances.try_clone(),
            recipes=self._recipes.try_clone(),
            capacity=self._capacity,
        )

    def create(
        self, initially_available: Int
    ) raises SemaphoreError -> Semaphore:
        if (
            initially_available < 0
            or initially_available > self._capacity.value()
        ):
            raise _error(SemaphoreError.invalid_initial)
        try:
            var instance = self._instances.try_checkout()
            var waiters: PreparedMemory
            if not instance.value().waiters:
                raise MemoryError(MemoryError.InvalidLayout)
            waiters = instance.value().waiters.value().try_clone()
            # Exclusive checkout proves every prior permit and waiter retired.
            instance.value().available = initially_available
            instance.value().issued = initially_available
            instance.value().closed = False
            instance.value().head = None
            instance.value().tail = None
            return Semaphore(
                unsafe_engine=PreparedSemaphore(
                    unsafe_state=instance^.share(), waiters=waiters^
                )
            )
        except error:
            raise SemaphoreError(SemaphoreError.memory_refused, error^)


struct _ReleasePermit(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[SemaphoreError]
    var _permit: Optional[PreparedSemaphorePermit]

    @staticmethod
    @inline(.always)
    def audit_capture():
        PreparedSemaphorePermit.audit_capture()

    def __init__(out self, var permit: PreparedSemaphorePermit):
        self._permit = permit^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self._permit:
            return None
        try:
            _ = self._permit.value().release_now()
        except error:
            self._permit = None
            return Outcome[Self.A, Self.E].failure(Self.E.expected(error^))
        self._permit = None
        return Outcome[Self.A, Self.E].success(None)

    def request_interrupt(mut self):
        pass  # The accepted scope obligation must refund the owned permit.

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _release_permit(
    unused: NoneType,
    var permit: PreparedSemaphorePermit,
    outcome: PrimaryOutcome[SemaphoreError],
) raises FailureReason[SemaphoreError] -> _ReleasePermit:
    return _ReleasePermit(permit^)
