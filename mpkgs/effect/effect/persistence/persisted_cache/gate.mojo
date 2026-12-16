"""Per-stable-key coordination through the existing FIFO semaphore primitive."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    WeakSlot,
    HasMemory,
)
from ...cache.index import CacheList
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect
from ...core.outcome import Outcome, Defect, LibraryDefect
from ...memory.admission import BoundedFailureReason
from ...runtime.poll import PendingOperation, RunContext
from ...concurrent.semaphore import (
    Semaphore,
    SemaphoreError,
    PositiveWeight,
    PreparedSemaphorePermit,
    _AcquireEffect,
    _acquire_failure,
)
from .identity import PersistedIdentity


@fieldwise_init
struct _Row(Movable):
    var key: PersistedIdentity
    var semaphore: WeakSlot[Semaphore]


struct _State(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var rows: CacheList[_Row]
    var controls: PreparedMemory

    def __init__(out self, controls: PreparedMemory) raises MemoryError:
        self.gate = BlockingSpinLock()
        self.rows = CacheList[_Row](controls)
        self.controls = controls.try_clone()

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PersistedIdentity]()
        require_owned_capture[Semaphore]()


@fieldwise_init
struct _Handle(Movable, UnsafeAuditedCapture):
    var table: SharedSlot[_State]
    var key: PersistedIdentity
    var semaphore: SharedSlot[Semaphore]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_State]()

    def __deinit__(deinit self):
        var removed: Optional[_Row] = None
        var state = self.table._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if self.semaphore.is_unique():
                for index in range(len(state[].rows)):
                    ref row = state[].rows.get(index)
                    if (
                        row.key.equals(self.key)
                        and row.semaphore._unsafe_header
                        == self.semaphore._unsafe_header
                        and row.semaphore._unsafe_index
                        == self.semaphore._unsafe_index
                    ):
                        removed = state[].rows.remove(index)
                        break
        # No last-semaphore/identity drop runs under the index gate.
        _ = removed^
        _ = self.semaphore^
        _ = self.key^
        _ = self.table^


@fieldwise_init
struct CacheGatePermit(Movable, UnsafeAuditedCapture):
    var _permit: PreparedSemaphorePermit
    var _handle: _Handle

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedSemaphorePermit]()
        require_owned_capture[_Handle]()

    def __deinit__(deinit self):
        # An issued permit retires before the final handle can remove its gate.
        _ = self._permit^
        _ = self._handle^


@fieldwise_init
struct CacheGate(Movable, UnsafeAuditedCapture):
    var _state: SharedSlot[_State]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_State]()

    @staticmethod
    def new(controls: PreparedMemory) raises MemoryError -> Self:
        return Self(
            controls.reserve[_State]().initialize(_State(controls)).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def handle(self, key: PersistedIdentity) raises SemaphoreError -> _Handle:
        var table: SharedSlot[_State]
        var identity: PersistedIdentity
        try:
            table = self._state.try_clone()
            identity = key.try_clone()
        except error:
            raise _memory(error)
        var state = table._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var replacement = -1
            for index in range(len(state[].rows)):
                ref row = state[].rows.get(index)
                if not row.key.equals(key):
                    continue
                var prior: Optional[SharedSlot[Semaphore]]
                try:
                    prior = row.semaphore.upgrade()
                except error:
                    raise _memory(error)
                if prior:
                    return _Handle(table^, identity^, prior.take())
                replacement = index
                break
            var value = Semaphore.full(state[].controls, PositiveWeight(1))
            try:
                var semaphore = (
                    state[]
                    .controls.reserve[Semaphore]()
                    .initialize(value^)
                    .share()
                )
                var weak = semaphore.downgrade()
                var stored = key.try_clone()
                if replacement < 0:
                    state[].rows.try_reserve_additional(1)
                if replacement >= 0:
                    _ = state[].rows.remove(replacement)
                state[].rows.push_reserved(_Row(stored^, weak^))
                return _Handle(table^, identity^, semaphore^)
            except error:
                raise _memory(error)

    def acquire[
        R: HasMemory
    ](
        self, var key: PersistedIdentity, mut construction: PreparedMemory
    ) -> Effect[CacheGatePermit, SemaphoreError, R]:
        try:
            return .pending_bounded[_Capture, _Acquire, 0, _start[R], _memory](
                _Capture(self.try_clone(), key^), construction
            )
        except error:
            return .refused(error^, _memory)


@fieldwise_init
struct _Capture(Movable, UnsafeAuditedCapture):
    var gate: CacheGate
    var key: PersistedIdentity

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[CacheGate]()
        require_owned_capture[PersistedIdentity]()


struct _Acquire(PendingOperation, UnsafeAuditedCapture):
    comptime A = CacheGatePermit
    comptime E = BoundedFailureReason[SemaphoreError, 0]
    var handle: Optional[_Handle]
    var wait: Optional[_AcquireEffect]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_Handle]()
        require_owned_capture[_AcquireEffect]()

    def __init__(
        out self,
        var handle: Optional[_Handle],
        var wait: Optional[_AcquireEffect],
        var initial: Optional[Self.E],
    ):
        self.handle = handle^
        self.wait = wait^
        self.initial = initial^

    def __deinit__(deinit self):
        _ = self.wait^
        _ = self.handle^
        _ = self.initial^

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if self.wait:
            self.wait.value().request_interrupt()

    def _finish(
        mut self, var result: Outcome[PreparedSemaphorePermit, Self.E]
    ) -> Outcome[Self.A, Self.E]:
        var permit: PreparedSemaphorePermit
        try:
            permit = result^.take()
        except error:
            self.wait = None
            self.handle = None
            return .failure(error^)
        var handle = self.handle.take()
        self.wait = None
        return .success(CacheGatePermit(permit^, handle^))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.initial:
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if self.wait:
            var result = self.wait.value().poll(context)
            if result:
                return self._finish(result.take())
        return None

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self.initial:
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if self.wait:
            return self._finish(self.wait.value().settle_driver_loss_outcome())
        return .failure(self.driver_lost())


def _memory(error: MemoryError) -> SemaphoreError:
    return SemaphoreError(SemaphoreError.memory_refused, error.copy())


def _start[R: HasMemory](capture: _Capture, mut environment: R) -> _Acquire:
    var handle: _Handle
    try:
        handle = capture.gate.handle(capture.key)
    except error:
        return _Acquire(None, None, _acquire_failure(error^))
    try:
        var wait = _AcquireEffect(
            handle.semaphore.value()._engine.acquire(PositiveWeight(1))
        )
        return _Acquire(handle^, wait^, None)
    except error:
        return _Acquire(handle^, None, _acquire_failure(error^))
