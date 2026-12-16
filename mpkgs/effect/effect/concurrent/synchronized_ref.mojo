"""Bounded immutable versions and FIFO serialized reference transactions."""
from std.sys import size_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.builtin._coroutine import AnyCoroutine
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
    Region,
    MemoryPlan,
    Partition,
    RegionKey,
    _checked_add,
)
from ..runtime.poll import PendingOperation, RunContext
from .semaphore import (
    Semaphore,
    SemaphoreMemory,
    PreparedSemaphoreAcquire,
    PreparedSemaphorePermit,
    PositiveWeight,
    SemaphoreError,
)


@fieldwise_init
struct SynchronizedRefError(Copyable, Movable, Writable):
    var code: Int
    var memory: Optional[MemoryError]
    var admission: Optional[SemaphoreError]
    comptime memory_refused = 1
    comptime admission_refused = 2
    comptime interrupted = 3
    comptime driver_lost = 4


def _memory(error: MemoryError) -> SynchronizedRefError:
    return SynchronizedRefError(
        SynchronizedRefError.memory_refused, error.copy(), None
    )


def _admission(var error: SemaphoreError) -> SynchronizedRefError:
    return SynchronizedRefError(
        SynchronizedRefError.admission_refused, None, error^
    )


@fieldwise_init
struct Snapshot[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Retain an immutable physical version without copying its payload."""

    var _owner: SharedSlot[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def with_now[
        B: Movable, Inspect: def(Self.T) -> B
    ](self, inspect: Inspect) -> B:
        return inspect(self._owner.value())


struct _State[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var current: SharedSlot[Self.T]
    var versions: PreparedMemory
    var writers: Semaphore

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(
        out self,
        var current: SharedSlot[Self.T],
        var versions: PreparedMemory,
        var writers: Semaphore,
    ):
        self.gate = BlockingSpinLock()
        self.current = current^
        self.versions = versions^
        self.writers = writers^

    def replace_locked(
        mut self, var replacement: SharedSlot[Self.T]
    ) -> SharedSlot[Self.T]:
        var previous = self.current^
        self.current = replacement^
        return previous^


struct _Instances:
    pass


struct _Versions:
    pass


struct _Gates:
    pass


@fieldwise_init
struct SynchronizedRefMemory[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _instances: PreparedMemory
    var _versions: PreparedMemory
    var _writers: SemaphoreMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    @staticmethod
    def storage_bytes(
        instances: Int,
        versions: Int,
        waiters: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        return _checked_add(
            PreparedMemory.storage_bytes(0, 0, alignment),
            _checked_add(
                PreparedMemory.storage_bytes(
                    instances, size_of[_State[Self.T]](), alignment
                ),
                _checked_add(
                    PreparedMemory.storage_bytes(
                        versions, size_of[Self.T](), alignment
                    ),
                    SemaphoreMemory.storage_bytes(
                        instances, waiters, alignment
                    ),
                ),
            ),
        )

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        instances: Int,
        versions: Int,
        waiters: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises SynchronizedRefError -> Self:
        var instance_memory: PreparedMemory
        var version_memory: PreparedMemory
        var writers: SemaphoreMemory
        var gate_region: Region[_Gates]
        var plan: MemoryPlan
        try:
            # Queue backing is separately charged to the same supplied authority.
            var gate_layout = SemaphoreMemory.instance_layout()
            var total = _checked_add(
                PreparedMemory.storage_bytes(0, 0, alignment),
                _checked_add(
                    PreparedMemory.storage_bytes(
                        instances, size_of[_State[Self.T]](), alignment
                    ),
                    _checked_add(
                        PreparedMemory.storage_bytes(
                            versions, size_of[Self.T](), alignment
                        ),
                        PreparedMemory.storage_bytes(
                            instances, gate_layout.size(), alignment
                        ),
                    ),
                ),
            )
            plan = MemoryPlan(total, backing=memory, alignment=alignment)
            var controls = plan.partition(
                Partition[_Instances](
                    instances, size_of[_State[Self.T]](), alignment
                )
            )
            var values = plan.partition(
                Partition[_Versions](versions, size_of[Self.T](), alignment)
            )
            var gates = plan.partition(
                Partition[_Gates](instances, gate_layout.size(), alignment)
            )
            instance_memory = controls.select(
                RegionKey[_Instances]()
            ).try_clone()
            version_memory = values.select(RegionKey[_Versions]()).try_clone()
            gate_region = gates^
        except error:
            raise _memory(error)
        try:
            writers = SemaphoreMemory.prepare(
                gate_region^,
                memory,
                PositiveWeight(1),
                waiters,
                memory,
                alignment,
            )
        except error:
            _ = plan^.seal()
            raise _admission(error^)
        _ = plan^.seal()
        return Self(instance_memory^, version_memory^, writers^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._instances.try_clone(),
            self._versions.try_clone(),
            self._writers.try_clone(),
        )

    def reserve(
        self,
    ) raises SynchronizedRefError -> SynchronizedRefReservation[Self.T]:
        var state: Reservation[_State[Self.T]]
        var value: Reservation[Self.T]
        var versions: PreparedMemory
        try:
            state = self._instances.reserve[_State[Self.T]]()
            value = self._versions.reserve[Self.T]()
            versions = self._versions.try_clone()
        except error:
            raise _memory(error)
        var writers: Semaphore
        try:
            writers = self._writers.create(1)
        except error:
            raise _admission(error^)
        return SynchronizedRefReservation[Self.T](
            state^, value^, versions^, writers^
        )


@fieldwise_init
struct SynchronizedRefReservation[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _state: Reservation[_State[Self.T]]
    var _value: Reservation[Self.T]
    var _versions: PreparedMemory
    var _writers: Semaphore

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def initialize(deinit self, var initial: Self.T) -> SynchronizedRef[Self.T]:
        var current = self._value^.initialize(initial^).share()
        return SynchronizedRef[Self.T](
            self._state
            ^.initialize(
                _State[Self.T](current^, self._versions^, self._writers^)
            ).share()
        )


@fieldwise_init
struct SynchronizedRefRefusal[T: Movable & Deinitable](Movable):
    var reason: SynchronizedRefError
    var initial: Self.T

    def take_initial(deinit self) -> Self.T:
        return self.initial^


@fieldwise_init
struct SynchronizedRef[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _state: SharedSlot[_State[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    @staticmethod
    def prepare(
        memory: SynchronizedRefMemory[Self.T], var initial: Self.T
    ) -> Outcome[Self, SynchronizedRefRefusal[Self.T]]:
        try:
            var reservation = memory.reserve()
            return Outcome[Self, SynchronizedRefRefusal[Self.T]].success(
                reservation^.initialize(initial^)
            )
        except error:
            return Outcome[Self, SynchronizedRefRefusal[Self.T]].failure(
                SynchronizedRefRefusal[Self.T](error^, initial^)
            )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def read_now(self) raises MemoryError -> Snapshot[Self.T]:
        var state = self._state._unsafe_mut_pointer()
        var snapshot: Snapshot[Self.T]
        with BlockingScopedLock(Pointer(to=state[].gate)):
            snapshot = Snapshot[Self.T](state[].current.try_clone())
        _ = self._state
        return snapshot^

    def begin_write(
        self,
    ) raises SynchronizedRefError -> SynchronizedRefAcquire[Self.T]:
        var owner: Self
        var candidate: Reservation[Self.T]
        try:
            owner = self.try_clone()
            candidate = self._state.value().versions.reserve[Self.T]()
        except error:
            raise _memory(error)
        var acquisition: PreparedSemaphoreAcquire
        try:
            acquisition = self._state.value().writers._engine.acquire(
                PositiveWeight(1)
            )
        except error:
            raise _admission(error^)
        return SynchronizedRefAcquire[Self.T](owner^, candidate^, acquisition^)


@fieldwise_init
struct SynchronizedRefAcquire[T: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = SynchronizedRefWrite[Self.T]
    comptime E = SynchronizedRefError
    var _owner: Optional[SynchronizedRef[Self.T]]
    var _candidate: Optional[Reservation[Self.T]]
    var _acquisition: PreparedSemaphoreAcquire

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        var ready = self._acquisition.poll(context)
        if not ready:
            return None
        try:
            var result = ready.take()
            var permit = result^.take()
            return Outcome[Self.A, Self.E].success(
                Self.A(self._owner.take(), self._candidate.take(), permit^)
            )
        except error:
            return Outcome[Self.A, Self.E].failure(_admission(error^))

    def request_interrupt(mut self):
        self._acquisition.request_interrupt()

    def _register_native(mut self, handle: AnyCoroutine):
        self._acquisition._register_native(handle)

    def cancelled(self) -> Self.E:
        return Self.E(Self.E.interrupted, None, None)

    def driver_lost(self) -> Self.E:
        return Self.E(Self.E.driver_lost, None, None)


@fieldwise_init
struct SynchronizedRefWrite[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """An admitted candidate and writer permit. Dropping leaves current unchanged.
    """

    var _owner: SynchronizedRef[Self.T]
    var _candidate: Optional[Reservation[Self.T]]
    var _permit: PreparedSemaphorePermit

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def snapshot(self) raises MemoryError -> Snapshot[Self.T]:
        return self._owner.read_now()

    def commit(
        mut self, var replacement: Self.T
    ) raises SynchronizedRefError -> Snapshot[Self.T]:
        if not self._candidate:
            raise _memory(MemoryError(MemoryError.ConstructionUnbound))
        var next = self._candidate.take().initialize(replacement^).share()
        var previous: SharedSlot[Self.T]
        var state = self._owner._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            previous = state[].replace_locked(next^)
        _ = self._owner
        return Snapshot[Self.T](previous^)

    def release(deinit self) raises SynchronizedRefError:
        try:
            _ = self._permit.release_now()
        except error:
            raise _admission(error^)

    def abort(deinit self) raises SynchronizedRefError:
        try:
            _ = self._permit.release_now()
        except error:
            raise _admission(error^)


comptime PreparedSynchronizedRef[T: Movable & Deinitable] = SynchronizedRef[T]
comptime PreparedSynchronizedWrite[
    T: Movable & Deinitable
] = SynchronizedRefWrite[T]
