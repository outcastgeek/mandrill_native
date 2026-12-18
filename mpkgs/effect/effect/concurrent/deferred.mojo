"""Physically admitted first-write completion and shared observation.

One prepared slot retains the canonical outcome; each pending waiter owns its
own stable slot. No payload is cloned by publication or shared observation.
"""
from std.atomic import Atomic, Ordering
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.sys import size_of, align_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.lock import OwnedSpinLock
from ..memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
    SharedSlot,
)
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
)
from ..runtime.poll import RunContext, PendingOperation
from ..runtime.wake import _RunWake, _schedule_resume
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit


@fieldwise_init
struct DeferredError(Copyable, Movable, Writable):
    """A consumed/shared outcome or a refused physical retention."""

    comptime Consumed = 1
    comptime Shared = 2
    comptime Memory = 3
    var code: Int
    var memory_code: Int


struct _WaitRecord(Movable):
    var next: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var previous: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var handle: Optional[AnyCoroutine]
    var driver_wake: Optional[_RunWake]
    var linked: Bool
    var cancelled: Atomic[Int64]

    def __init__(out self):
        self.next = None
        self.previous = None
        self.handle = None
        self.driver_wake = None
        self.linked = False
        self.cancelled = Atomic[Int64](0)


struct _State[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var lock: BlockingSpinLock
    var lock_owner: Int
    var inspection: OwnedSpinLock
    var outcome: Optional[Exit[Self.A, Self.E]]
    var published: Atomic[Int64]
    var consumed: Bool
    var observers: Int
    var head: Optional[Pointer[_WaitRecord, MutUnsafeUntrackedOrigin]]

    def __init__(out self):
        self.lock = BlockingSpinLock()
        self.lock_owner = 0
        self.inspection = OwnedSpinLock()
        self.outcome = None
        self.published = Atomic[Int64](0)
        self.consumed = False
        self.observers = 0
        self.head = None

    def install_locked(mut self, var outcome: Exit[Self.A, Self.E]):
        """Caller holds gate; transfer canonical ownership through self's origin.
        """
        self.outcome = outcome^
        self.published.store[ordering=Ordering.release](1)

    def take_locked(mut self) -> Exit[Self.A, Self.E]:
        """Caller checked published/unshared; transfer the original owner once.
        """
        self.consumed = True
        return self.outcome.take()

    def acquire(mut self):
        var marker = 0
        var key = Int(Pointer(to=marker)) | 1
        self.lock.lock(key)
        self.lock_owner = key

    def release(mut self):
        var key = self.lock_owner
        self.lock_owner = 0
        _ = self.lock.unlock(key)

    def unlink(mut self, record: Pointer[_WaitRecord, MutUnsafeUntrackedOrigin]):
        # Caller holds lock. The registration owner keeps record initialized
        # until unlink finishes; linked pointers never outlive that owner.
        if not record[].linked:
            return
        if case .some(previous) = record[].previous:
            previous[].next = record[].next
        else:
            self.head = record[].next
        if case .some(next_record) = record[].next:
            next_record[].previous = record[].previous
        record[].next = None
        record[].previous = None
        record[].linked = False

    def take_notification(
        mut self,
        record: Pointer[_WaitRecord, MutUnsafeUntrackedOrigin],
    ) -> Tuple[Optional[AnyCoroutine], Optional[_RunWake]]:
        self.unlink(record)
        var handle = record[].handle
        record[].handle = None
        var driver: Optional[_RunWake] = None
        if record[].driver_wake:
            driver = record[].driver_wake.take()
        return handle, driver^

    def cancel(mut self, record: Pointer[_WaitRecord, MutUnsafeUntrackedOrigin]):
        self.acquire()
        record[].cancelled.store[ordering=Ordering.release](1)
        var handle, driver = self.take_notification(record)
        self.release()
        _resume_notification(handle, driver^)


def _resume_notification(
    handle: Optional[AnyCoroutine], var driver: Optional[_RunWake]
):
    if case .some(coroutine) = handle:
        _schedule_resume(coroutine)
    if case .some(ref wake) = driver:
        wake.notify()


struct SharedExit[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """An owning observation of the original outcome, with borrowed inspection.
    """

    var _unsafe_state: SharedSlot[_State[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self, *, var unsafe_state: SharedSlot[_State[Self.A, Self.E]]
    ):
        """Unsafe: transfer one retained state owner and one observer count.

        The state must be published, unconsumed and have a canonical exit.
        Only try_share/try_clone establish this synchronized count ownership.
        """
        self._unsafe_state = unsafe_state^

    def __deinit__(deinit self):
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].acquire()
        state[].observers -= 1
        state[].release()
        _ = self._unsafe_state^

    def try_clone(self) raises MemoryError -> Self:
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].acquire()
        try:
            var retained = self._unsafe_state.try_clone()
            state[].observers += 1
            state[].release()
            return Self(unsafe_state=retained^)
        except error:
            state[].release()
            raise error^

    def visit[
        B: Movable,
        Success: def(Self.A) -> B,
        Failure: def(FailureReason[Self.E]) -> B,
    ](self, success: Success, failure: Failure,) -> B:
        """Inspect without copying; metadata queries can reenter this cell.

        Observers prevent owned consumption, so the outcome stays initialized
        while this borrow is live. A separate gate serializes non-Sync payload
        inspection. Callbacks must not recursively inspect this same payload.
        """
        var state = self._unsafe_state._unsafe_mut_pointer()
        # This SharedExit pins the immutable canonical outcome. Do not hold
        # the state gate across user code: share/clone/take-refusal need it.
        state[].inspection.lock()
        var out = state[].outcome.value().visit(success, failure)
        state[].inspection.unlock()
        return out^

    def borrow[
        origin: ImmOrigin
    ](ref[origin] self) -> Optional[PreparedExitBorrow[origin, Self.A, Self.E]]:
        """Borrow the retained outcome cell without cloning either channel."""
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].inspection.lock()
        if not state[].outcome:
            state[].inspection.unlock()
            return None
        return PreparedExitBorrow[origin, Self.A, Self.E](state)


struct PreparedExitBorrow[
    origin: ImmOrigin,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](Movable):
    """Scoped immutable borrow of the retained outcome cell while its guard is held.
    """

    var _state: Pointer[_State[Self.A, Self.E], MutUnsafeUntrackedOrigin]
    var _held: Bool

    def __init__(
        out self, state: Pointer[_State[Self.A, Self.E], MutUnsafeUntrackedOrigin]
    ):
        self._state = state
        self._held = True

    def __init__(out self, *, deinit move: Self):
        self._state = move._state
        self._held = move._held

    def __deinit__(deinit self):
        if self._held:
            self._state[].inspection.unlock()

    def get(ref self) -> ref[self] Exit[Self.A, Self.E]:
        var pointer = Pointer(to=self._state[].outcome.value())
        # SAFETY: this guard holds inspection.lock() pinning the immutable outcome.
        return Pointer[Exit[Self.A, Self.E], origin_of(self)](
            unsafe_from_address=Int(pointer)
        )[]


struct PreparedDeferredError(Copyable, Movable, Writable):
    """Either physical sharing was refused or the outcome was already consumed.
    """

    comptime Memory = 1
    comptime Library = 2
    var code: Int
    var memory_error: Optional[MemoryError]
    var library_defect: Optional[LibraryDefect]

    def __init__(
        out self,
        code: Int,
        var memory_error: Optional[MemoryError] = None,
        library_defect: Optional[LibraryDefect] = None,
    ):
        self.code = code
        self.memory_error = memory_error^
        self.library_defect = library_defect

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(Self.Memory, Optional(error.copy()), None)

    @staticmethod
    def library(defect: LibraryDefect) -> Self:
        return Self(Self.Library, None, Optional(defect))

    def is_memory(self) -> Bool:
        return self.code == Self.Memory

    def is_library(self) -> Bool:
        return self.code == Self.Library

    def write_to[W: Writer](self, mut writer: W):
        if self.is_memory():
            writer.write("PreparedDeferredError.Memory")
        else:
            writer.write("PreparedDeferredError.Library")


struct _DeferredStateRegion:
    pass


struct _DeferredListenerRegion:
    pass


struct Deferred[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """A first-write cell backed by the supplied application's prepared memory.
    """

    var _unsafe_state: SharedSlot[_State[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The counted state owns the exit and each linked waiter until detach.
        # Its opaque pointer fields never refer to an application's borrowed A/E.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self, *, var unsafe_state: SharedSlot[_State[Self.A, Self.E]]
    ):
        """Unsafe: transfer one owner of a fully initialized completion state.
        """
        self._unsafe_state = unsafe_state^

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        """Acquire the physical outcome/control slot before exposing a producer.
        """
        return Self(
            unsafe_state=memory.reserve[_State[Self.A, Self.E]]()
            .initialize(_State[Self.A, Self.E]())
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._unsafe_state.try_clone())

    def _is_published(self) -> Bool:
        return (
            self._unsafe_state.value().published.load[
                ordering=Ordering.acquire
            ]()
            != 0
        )

    def _reset_exclusive(
        mut self,
    ) raises MemoryError where Self.A == NoneType and Self.E == NoneType:
        if not self._unsafe_state.is_unique():
            raise MemoryError(MemoryError.Busy)
        # Uniqueness excludes other listeners, observers and producers.
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].outcome = None
        state[].published.store[ordering=Ordering.release](0)
        state[].consumed = False

    def publish_now(
        self, var candidate: Exit[Self.A, Self.E]
    ) -> Optional[Exit[Self.A, Self.E]]:
        """Publish an unclassified complete exit; return a duplicate unchanged.
        """
        if (
            self._unsafe_state.value().published.load[
                ordering=Ordering.acquire
            ]()
            != 0
        ):
            return candidate^
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].acquire()
        if state[].published.load[ordering=Ordering.relaxed]() != 0:
            state[].release()
            return candidate^
        state[].install_locked(candidate^)
        state[].release()
        self._notify()
        return None

    def publish_expected_outcome(
        self, var candidate: Outcome[Self.A, Self.E]
    ) -> Optional[Outcome[Self.A, Self.E]]:
        """Lift success/expected E, preserving the original duplicate candidate.
        """
        if (
            self._unsafe_state.value().published.load[
                ordering=Ordering.acquire
            ]()
            != 0
        ):
            return candidate^
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].acquire()
        if state[].published.load[ordering=Ordering.relaxed]() != 0:
            state[].release()
            return candidate^
        var stored: Exit[Self.A, Self.E]
        try:
            stored = Exit[Self.A, Self.E].success(candidate^.take())
        except error:
            stored = Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].expected(error^)
            )
        state[].install_locked(stored^)
        state[].release()
        self._notify()
        return None

    def _notify(self):
        comptime _NOTIFY_BATCH = 16
        var state = self._unsafe_state._unsafe_mut_pointer()
        var handles = Array[Optional[AnyCoroutine], _NOTIFY_BATCH]()
        var drivers = Array[Optional[_RunWake], _NOTIFY_BATCH]()
        while True:
            var count = 0
            var more = False
            state[].acquire()
            while state[].head:
                var record = state[].head.value()
                var handle, driver = state[].take_notification(record)
                if Bool(handle) or Bool(driver):
                    handles[count] = handle
                    drivers[count] = driver^
                    count += 1
                    if count == _NOTIFY_BATCH:
                        more = Bool(state[].head)
                        break
            state[].release()
            for index in range(count):
                var handle: Optional[AnyCoroutine] = None
                if handles[index]:
                    handle = handles[index].take()
                var driver: Optional[_RunWake] = None
                if drivers[index]:
                    driver = drivers[index].take()
                _resume_notification(handle, driver^)
            if not more:
                break
        _ = self._unsafe_state

    def try_share(
        self,
    ) raises DeferredError -> Optional[SharedExit[Self.A, Self.E]]:
        """Retain the canonical cell without cloning A/E; None means pending."""
        return Self._share(self._unsafe_state)

    @staticmethod
    def _share(
        owner: SharedSlot[_State[Self.A, Self.E]]
    ) raises DeferredError -> Optional[SharedExit[Self.A, Self.E]]:
        if owner.value().published.load[ordering=Ordering.acquire]() == 0:
            return None
        var state = owner._unsafe_mut_pointer()
        state[].acquire()
        if state[].consumed:
            state[].release()
            raise DeferredError(DeferredError.Consumed, 0)
        if state[].published.load[ordering=Ordering.relaxed]() == 0:
            state[].release()
            return None
        try:
            var retained = owner.try_clone()
            state[].observers += 1
            state[].release()
            return SharedExit[Self.A, Self.E](unsafe_state=retained^)
        except error:
            state[].release()
            raise DeferredError(DeferredError.Memory, error.code)

    def try_take_owned(
        self,
    ) raises DeferredError -> Optional[Exit[Self.A, Self.E]]:
        """Move the canonical outcome once; refuse while shared owners exist."""
        if (
            self._unsafe_state.value().published.load[
                ordering=Ordering.acquire
            ]()
            == 0
        ):
            return None
        var state = self._unsafe_state._unsafe_mut_pointer()
        state[].acquire()
        if state[].consumed:
            state[].release()
            raise DeferredError(DeferredError.Consumed, 0)
        if state[].observers != 0:
            state[].release()
            raise DeferredError(DeferredError.Shared, 0)
        if state[].published.load[ordering=Ordering.relaxed]() == 0:
            state[].release()
            return None
        var result = state[].take_locked()
        state[].release()
        return result^

    def wait(
        self, memory: PreparedMemory
    ) raises MemoryError -> DeferredWait[Self.A, Self.E]:
        """Admit one registration before waiting; refusal leaves the cell alone.
        """
        var retained = self._unsafe_state.try_clone()
        var record = (
            memory.reserve[_WaitRecord]().initialize(_WaitRecord()).share()
        )
        if (
            self._unsafe_state.value().published.load[
                ordering=Ordering.acquire
            ]()
            == 0
        ):
            var state = self._unsafe_state._unsafe_mut_pointer()
            # SAFETY: record is pinned by the returned lease; its destructor unlinks
            # under the state lock before releasing this storage.
            var pointer = record._unsafe_mut_pointer()
            state[].acquire()
            if state[].published.load[ordering=Ordering.relaxed]() == 0:
                pointer[].next = state[].head
                if case .some(head) = state[].head:
                    head[].previous = pointer
                pointer[].linked = True
                state[].head = pointer
            state[].release()
        return DeferredWait[Self.A, Self.E](
            unsafe_state=retained^, unsafe_record=record^
        )


struct DeferredWait[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """An admitted listener; dropping/cancelling it leaves completion unchanged.
    """

    var _unsafe_state: SharedSlot[_State[Self.A, Self.E]]
    var _unsafe_record: SharedSlot[_WaitRecord]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # These leases retain both the linked record and its publication gate.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State[Self.A, Self.E]],
        var unsafe_record: SharedSlot[_WaitRecord],
    ):
        """Unsafe: transfer matching state/record owners after wait admission.

        The record is initialized and linked under this state's lock while
        pending. This wrapper must unlink it before retiring its record owner.
        """
        self._unsafe_state = unsafe_state^
        self._unsafe_record = unsafe_record^

    def __deinit__(deinit self):
        self.cancel()

    def _retire_listener(deinit self) -> Deferred[Self.A, Self.E]:
        """Return the listener slot while keeping the state owner."""
        self.cancel()
        _ = self._unsafe_record^
        return Deferred[Self.A, Self.E](unsafe_state=self._unsafe_state^)

    def cancel(mut self):
        """Unregister before retiring the slot; wake a live native awaiter once.
        """
        var state = self._unsafe_state._unsafe_mut_pointer()
        var pointer = self._unsafe_record._unsafe_mut_pointer()
        state[].cancel(pointer)
        _ = self._unsafe_record
        _ = self._unsafe_state

    def cancellation(
        self,
    ) raises MemoryError -> WaitCancellation[Self.A, Self.E]:
        """Retain an independent cancellation authority before native awaiting.
        """
        var state = self._unsafe_state.try_clone()
        var record = self._unsafe_record.try_clone()
        return WaitCancellation[Self.A, Self.E](
            unsafe_state=state^, unsafe_record=record^
        )

    def poll(mut self, context: RunContext) -> Optional[Bool]:
        """None is pending, True is published, False is local cancellation."""
        if context.interrupted():
            self.cancel()
            return False
        if (
            self._unsafe_record.value().cancelled.load[
                ordering=Ordering.acquire
            ]()
            != 0
        ):
            return False
        if (
            self._unsafe_state.value().published.load[
                ordering=Ordering.acquire
            ]()
            != 0
        ):
            return True
        return None

    def _poll_effect(
        mut self, mut context: RunContext
    ) raises MemoryError -> Optional[Bool]:
        if not context._wake:
            return self.poll(context)
        if context.interrupted():
            self.cancel()
            return False
        if (
            self._unsafe_record.value().cancelled.load[
                ordering=Ordering.acquire
            ]()
            != 0
        ):
            return False
        if (
            self._unsafe_state.value().published.load[
                ordering=Ordering.acquire
            ]()
            != 0
        ):
            return True
        var state = self._unsafe_state._unsafe_mut_pointer()
        var record = self._unsafe_record._unsafe_mut_pointer()
        state[].acquire()
        if record[].cancelled.load[ordering=Ordering.relaxed]() != 0:
            state[].release()
            return False
        if state[].published.load[ordering=Ordering.relaxed]() != 0:
            state[].release()
            return True
        try:
            context._arm_wake(record[].driver_wake)
        except error:
            state[].release()
            raise error^
        state[].release()
        return None

    def try_share(
        self,
    ) raises DeferredError -> Optional[SharedExit[Self.A, Self.E]]:
        """Retain the completed canonical outcome without consuming this waiter.
        """
        return Deferred[Self.A, Self.E]._share(self._unsafe_state)

    def _register(mut self, handle: AnyCoroutine):
        var state = self._unsafe_state._unsafe_mut_pointer()
        var pointer = self._unsafe_record._unsafe_mut_pointer()
        state[].acquire()
        var ready = (
            state[].published.load[ordering=Ordering.relaxed]() != 0
            or pointer[].cancelled.load[ordering=Ordering.relaxed]() != 0
        )
        if not ready:
            pointer[].handle = handle
        state[].release()
        _ = self._unsafe_state
        _ = self._unsafe_record
        if ready:
            _schedule_resume(handle)

    @inline(.always)
    def __await__(mut self) -> Bool:
        """Suspend using this admitted registration; native coroutine owns its frame.
        """
        var context = RunContext()
        var result = self.poll(context)
        if not result:

            @inline(.always)
            def register(handle: AnyCoroutine) {mut self}:
                self._register(handle)

            _suspend_async(register)
            result = self.poll(context)
        return result.or_else(False)


trait DeferredErrors(Movable):
    """Non-raising classification for an admitted shared-observation operation.
    """

    comptime E: Movable & Deinitable

    @staticmethod
    def cancelled() -> Self.E:
        ...

    @staticmethod
    def driver_lost() -> Self.E:
        ...

    @staticmethod
    def deferred(error: DeferredError) -> Self.E:
        ...


@fieldwise_init
struct DeferredWaitOperation[
    Value: Movable & Deinitable,
    Failure: Movable & Deinitable,
    Policy: DeferredErrors,
](PendingOperation):
    """Poll/driver bridge; the admitted waiter must be obtained before starting.
    """

    comptime A = SharedExit[Self.Value, Self.Failure]
    comptime E = Self.Policy.E
    var waiter: DeferredWait[Self.Value, Self.Failure]
    var settled: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.settled:
            return None
        var ready: Optional[Bool]
        try:
            ready = self.waiter._poll_effect(context)
        except error:
            self.settled = True
            self.waiter.cancel()
            return Outcome[Self.A, Self.E].failure(
                Self.Policy.deferred(
                    DeferredError(DeferredError.Memory, error.code)
                )
            )
        if not ready:
            return None
        self.settled = True
        if not ready.or_else(False):
            return Outcome[Self.A, Self.E].failure(Self.Policy.cancelled())
        try:
            var observed = self.waiter.try_share()
            if observed:
                return Outcome[Self.A, Self.E].success(observed.take())
            return Outcome[Self.A, Self.E].failure(
                Self.Policy.deferred(DeferredError(DeferredError.Consumed, 0))
            )
        except error:
            return Outcome[Self.A, Self.E].failure(Self.Policy.deferred(error))

    def cancelled(self) -> Self.E:
        return Self.Policy.cancelled()

    def request_interrupt(mut self):
        self.waiter.cancel()

    def driver_lost(self) -> Self.E:
        return Self.Policy.driver_lost()


struct WaitCancellation[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable
):
    """An independent authority to cancel one wait, leaving its Deferred intact.
    """

    var _unsafe_state: SharedSlot[_State[Self.A, Self.E]]
    var _unsafe_record: SharedSlot[_WaitRecord]

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State[Self.A, Self.E]],
        var unsafe_record: SharedSlot[_WaitRecord],
    ):
        """Unsafe: retain the exact state and record of a live admitted wait.

        The record's handle may only be accessed under its matching state lock.
        Retaining this authority keeps that physical record from being reused.
        """
        self._unsafe_state = unsafe_state^
        self._unsafe_record = unsafe_record^

    def cancel(self):
        var state = self._unsafe_state._unsafe_mut_pointer()
        var record = self._unsafe_record._unsafe_mut_pointer()
        state[].cancel(record)
        _ = self._unsafe_record
        _ = self._unsafe_state


trait HasDeferred(HasMemory):
    """Select a completion and its independently bounded listener pool from R.
    """

    comptime Value: Movable & Deinitable
    comptime Failure: Movable & Deinitable

    def deferred(ref self) -> ref[self] Deferred[Self.Value, Self.Failure]:
        ...

    def deferred_listeners(ref self) -> ref[self] PreparedMemory:
        ...


struct _AwaitDeferred[
    Value: Movable & Deinitable,
    Failure: Movable & Deinitable,
    Policy: DeferredErrors,
    on_memory: def(MemoryError) thin -> Policy.E,
](PendingOperation):
    comptime A = SharedExit[Self.Value, Self.Failure]
    comptime E = Self.Policy.E
    comptime Wait = DeferredWaitOperation[Self.Value, Self.Failure, Self.Policy]
    var _wait: Optional[Self.Wait]
    var _refusal: Optional[MemoryError]

    def __init__(out self, var waiter: DeferredWait[Self.Value, Self.Failure]):
        self._wait = Self.Wait(waiter^, False)
        self._refusal = None

    def __init__(out self, var refusal: MemoryError):
        self._wait = None
        self._refusal = refusal^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._refusal:
            return Outcome[Self.A, Self.E].failure(
                Self.on_memory(self._refusal.take())
            )
        if case .some(ref waiter) = self._wait:
            return waiter.poll(context)
        return None

    def cancelled(self) -> Self.E:
        return Self.Policy.cancelled()

    def request_interrupt(mut self):
        if case .some(ref wait) = self._wait:
            wait.request_interrupt()

    def driver_lost(self) -> Self.E:
        return Self.Policy.driver_lost()


def _select_deferred[
    R: HasDeferred,
    Policy: DeferredErrors,
    on_memory: def(MemoryError) thin -> Policy.E,
](unused: NoneType, mut env: R) -> _AwaitDeferred[
    R.Value, R.Failure, Policy, on_memory
]:
    comptime Selected = _AwaitDeferred[R.Value, R.Failure, Policy, on_memory]
    try:
        return Selected(env.deferred().wait(env.deferred_listeners()))
    except error:
        return Selected(error^)


def await_shared_effect[
    R: HasDeferred,
    Policy: DeferredErrors,
    on_memory: def(MemoryError) thin -> Policy.E,
](mut construction: PreparedMemory) -> Effect[
    SharedExit[R.Value, R.Failure], Policy.E, R
]:
    """Build a cold shared wait; invocation selects and admits its listener in R.

    Wait cancellation never completes the Deferred. A stored expected failure
    remains observable data inside SharedExit rather than escaping as run E.
    """
    return Effect[SharedExit[R.Value, R.Failure], Policy.E, R].pending[
        NoneType,
        _AwaitDeferred[R.Value, R.Failure, Policy, on_memory],
        _select_deferred[R, Policy, on_memory],
        on_memory,
    ](None, construction)


comptime PreparedDeferred[
    A: Movable & Deinitable, E: Movable & Deinitable
] = Deferred[A, E]
comptime PreparedSharedExit[
    A: Movable & Deinitable, E: Movable & Deinitable
] = SharedExit[A, E]
comptime PreparedDeferredWait[
    A: Movable & Deinitable, E: Movable & Deinitable
] = DeferredWait[A, E]


struct _DeferredOneShotCell[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var lock: OwnedSpinLock
    var deferred: Deferred[Self.A, Self.E]
    var outcome: Optional[Exit[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var deferred: Deferred[Self.A, Self.E],
        var outcome: Exit[Self.A, Self.E],
    ):
        self.lock = OwnedSpinLock()
        self.deferred = deferred^
        self.outcome = Optional(outcome^)


struct _DeferredCompleteWithCapture[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var deferred: Deferred[Self.A, Self.E]
    var capture: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.C]()

    def __init__(
        out self, var deferred: Deferred[Self.A, Self.E], var capture: Self.C
    ):
        self.deferred = deferred^
        self.capture = capture^


struct _DeferredAwaitValueOp[
    Value: Movable & Deinitable, Failure: Movable & Deinitable
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.Failure]
    var waiter: Optional[DeferredWait[Self.Value, Self.Failure]]
    var failure: Optional[FailureReason[Self.Failure]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.Failure]()

    def __init__(out self, var waiter: DeferredWait[Self.Value, Self.Failure]):
        self.waiter = waiter^
        self.failure = None

    def __init__(out self, var failure: FailureReason[Self.Failure]):
        self.waiter = None
        self.failure = failure^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.Value, Self.Failure]]:
        if self.failure:
            return Exit[Self.Value, Self.Failure].failure(self.failure.take())
        if not self.waiter:
            return None
        var ready: Optional[Bool]
        try:
            ready = self.waiter.value()._poll_effect(context)
        except error:
            self.waiter.value().cancel()
            self.waiter = None
            return Exit[Self.Value, Self.Failure].failure(
                FailureReason[Self.Failure].refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        if not ready:
            return None
        var finished = self.waiter.take()
        if not ready.or_else(False):
            return Exit[Self.Value, Self.Failure].failure(
                FailureReason[Self.Failure].interrupted()
            )
        var deferred = finished^._retire_listener()
        try:
            var taken = deferred.try_take_owned()
            if taken:
                return taken.take()
            return Exit[Self.Value, Self.Failure].failure(
                FailureReason[Self.Failure].defected(
                    Defect.library(LibraryDefect.DeferredOutcomeConsumed)
                )
            )
        except error:
            if error.code == DeferredError.Memory:
                return Exit[Self.Value, Self.Failure].failure(
                    FailureReason[Self.Failure].refused(
                        Refusal(0, 0, 0, error.memory_code)
                    )
                )
            return Exit[Self.Value, Self.Failure].failure(
                FailureReason[Self.Failure].defected(
                    Defect.library(
                        LibraryDefect.DeferredOutcomeConsumed, code=error.code
                    )
                )
            )

    def cancelled(self) -> FailureReason[Self.Failure]:
        return FailureReason[Self.Failure].interrupted()

    def request_interrupt(mut self):
        if self.waiter:
            self.waiter.value().cancel()

    def driver_lost(self) -> FailureReason[Self.Failure]:
        return FailureReason[Self.Failure].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _DeferredWaitSource[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var deferred: Deferred[Self.A, Self.E]
    var listeners: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


def _make_deferred_leaf[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](unused: NoneType, mut env: R) -> Exit[Deferred[A, E], E]:
    try:
        return Exit[Deferred[A, E], E].success(
            Deferred[A, E].prepare(env.memory())
        )
    except error:
        return Exit[Deferred[A, E], E].failure(
            FailureReason[E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def _complete_once_leaf[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](cell: SharedSlot[_DeferredOneShotCell[A, E]], mut env: R) -> Exit[Bool, E]:
    _ = env
    var ptr = cell._unsafe_mut_pointer()
    ptr[].lock.lock()
    var candidate: Optional[Exit[A, E]] = None
    if ptr[].outcome:
        candidate = ptr[].outcome.take()
    ptr[].lock.unlock()
    if not candidate:
        return Exit[Bool, E].success(False)
    var rejected = ptr[].deferred.publish_now(candidate.take())
    var accepted = not Bool(rejected)
    _ = rejected^
    return Exit[Bool, E].success(accepted)


def _complete_with_leaf[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    C: Movable & Deinitable,
    factory: def(C) thin -> Exit[A, E],
    R: HasMemory,
](cap: _DeferredCompleteWithCapture[A, E, C], mut env: R) -> Exit[Bool, E]:
    _ = env
    var rejected = cap.deferred.publish_now(factory(cap.capture))
    var accepted = not Bool(rejected)
    _ = rejected^
    return Exit[Bool, E].success(accepted)


def _poll_shared_leaf[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](deferred: Deferred[A, E], mut env: R) -> Exit[Optional[SharedExit[A, E]], E]:
    _ = env
    try:
        return Exit[Optional[SharedExit[A, E]], E].success(deferred.try_share())
    except error:
        if error.code == DeferredError.Memory:
            return Exit[Optional[SharedExit[A, E]], E].failure(
                FailureReason[E].refused(Refusal(0, 0, 0, error.memory_code))
            )
        return Exit[Optional[SharedExit[A, E]], E].failure(
            FailureReason[E].defected(
                Defect.library(
                    LibraryDefect.DeferredOutcomeConsumed, code=error.code
                )
            )
        )


def _start_await_shared[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Policy: DeferredErrors,
    on_memory: def(MemoryError) thin -> Policy.E,
    R: HasMemory,
](source: _DeferredWaitSource[A, E], mut env: R) -> _AwaitDeferred[
    A, E, Policy, on_memory
]:
    _ = env
    try:
        return _AwaitDeferred[A, E, Policy, on_memory](
            source.deferred.wait(source.listeners)
        )
    except error:
        return _AwaitDeferred[A, E, Policy, on_memory](error^)


def _start_await_value[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    source: _DeferredWaitSource[A, E], mut env: R, context: RunContext
) raises MemoryError -> _DeferredAwaitValueOp[A, E]:
    _ = env
    _ = context
    try:
        return _DeferredAwaitValueOp[A, E](
            source.deferred.wait(source.listeners)
        )
    except error:
        return _DeferredAwaitValueOp[A, E](
            FailureReason[E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )


def deferred_storage_bytes[
    A: Movable & Deinitable, E: Movable & Deinitable
](listeners: Int) raises MemoryError -> Int:
    """Exact state and listener storage bytes for a prepared Deferred."""
    var state_bytes = PreparedMemory.storage_bytes(
        1, size_of[_State[A, E]](), align_of[_State[A, E]]()
    )
    var listener_bytes = 0
    if listeners > 0:
        listener_bytes = PreparedMemory.storage_bytes(
            listeners, size_of[_WaitRecord](), align_of[_WaitRecord]()
        )
    if state_bytes > Int.max - listener_bytes:
        raise MemoryError(MemoryError.InvalidLayout)
    return state_bytes + listener_bytes


def prepare_deferred_from_plan[
    A: Movable & Deinitable, E: Movable & Deinitable
](plan: MemoryPlan, listeners: Int) raises MemoryError -> Tuple[
    Deferred[A, E], PreparedMemory
]:
    """Prepare a Deferred and its dedicated listener memory directly from a MemoryPlan.
    """
    _ = deferred_storage_bytes[A, E](listeners)
    var state_region = plan.partition(
        Partition[_DeferredStateRegion](
            1, size_of[_State[A, E]](), align_of[_State[A, E]]()
        )
    )
    var listener_region = plan.partition(
        Partition[_DeferredListenerRegion](
            listeners, size_of[_WaitRecord](), align_of[_WaitRecord]()
        )
    )
    return (
        Deferred[A, E].prepare(state_region._memory),
        listener_region._memory.try_clone(),
    )


def deferred_make[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](construction: EffectConstruction[E, R]) -> Effect[Deferred[A, E], E, R]:
    """Create a lazy Deferred allocated from R's prepared memory on execution.
    """
    return Effect[Deferred[A, E], E, R].leaf_reason_with_storage[
        NoneType, _make_deferred_leaf[A, E, R]
    ](construction, None)


__extension Deferred:
    def complete[
        R: HasMemory
    ](
        self,
        var outcome: Exit[Self.A, Self.E],
        construction: EffectConstruction[Self.E, R],
    ) -> Effect[Bool, Self.E, R]:
        """Move a supplied outcome into this Deferred on first execution."""
        try:
            var cell = (
                construction.memory()
                .reserve[_DeferredOneShotCell[Self.A, Self.E]]()
                .initialize(
                    _DeferredOneShotCell[Self.A, Self.E](
                        self.try_clone(), outcome^
                    )
                )
                .share()
            )
            return Effect[Bool, Self.E, R].leaf_reason_with_storage[
                SharedSlot[_DeferredOneShotCell[Self.A, Self.E]],
                _complete_once_leaf[Self.A, Self.E, R],
            ](construction, cell^)
        except error:
            return .construction_refused(construction, error^)

    def complete_with[
        R: HasMemory,
        C: Movable & Deinitable,
        factory: def(C) thin -> Exit[Self.A, Self.E],
    ](
        self, var capture: C, construction: EffectConstruction[Self.E, R]
    ) -> Effect[Bool, Self.E, R]:
        """Produce a fresh owned candidate per execution; only the first wins.
        """
        require_owned_capture[C]()
        try:
            return Effect[Bool, Self.E, R].leaf_reason_with_storage[
                _DeferredCompleteWithCapture[Self.A, Self.E, C],
                _complete_with_leaf[Self.A, Self.E, C, factory, R],
            ](
                construction,
                _DeferredCompleteWithCapture[Self.A, Self.E, C](
                    self.try_clone(), capture^
                ),
            )
        except error:
            return .construction_refused(construction, error^)

    def succeed[
        R: HasMemory
    ](
        self, var value: Self.A, construction: EffectConstruction[Self.E, R]
    ) -> Effect[Bool, Self.E, R]:
        """Complete this Deferred with a success value on first execution."""
        return self.complete[R](
            Exit[Self.A, Self.E].success(value^), construction
        )

    def fail[
        R: HasMemory
    ](
        self, var error: Self.E, construction: EffectConstruction[Self.E, R]
    ) -> Effect[Bool, Self.E, R]:
        """Complete this Deferred with an expected failure on first execution.
        """
        return self.complete[R](
            Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].expected(error^)
            ),
            construction,
        )

    def poll_shared[
        R: HasMemory
    ](self, construction: EffectConstruction[Self.E, R]) -> Effect[
        Optional[SharedExit[Self.A, Self.E]], Self.E, R
    ]:
        """Non-blocking shared observation of this Deferred."""
        try:
            return Effect[
                Optional[SharedExit[Self.A, Self.E]], Self.E, R
            ].leaf_reason_with_storage[
                Self, _poll_shared_leaf[Self.A, Self.E, R]
            ](
                construction, self.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    def await_shared[
        R: HasMemory,
        Policy: DeferredErrors,
        on_memory: def(MemoryError) thin -> Policy.E,
    ](
        self,
        listeners: PreparedMemory,
        construction: EffectConstruction[Policy.E, R],
    ) -> Effect[SharedExit[Self.A, Self.E], Policy.E, R]:
        """Await shared observation without cloning A or E."""
        try:
            var source = _DeferredWaitSource[Self.A, Self.E](
                self.try_clone(), listeners.try_clone()
            )
            var mem = construction.memory().try_clone()
            return Effect[SharedExit[Self.A, Self.E], Policy.E, R].pending[
                _DeferredWaitSource[Self.A, Self.E],
                _AwaitDeferred[Self.A, Self.E, Policy, on_memory],
                _start_await_shared[Self.A, Self.E, Policy, on_memory, R],
                on_memory,
            ](source^, mem)
        except error:
            return .construction_refused(construction, error^)

    def await_value[
        R: HasMemory
    ](
        self,
        listeners: PreparedMemory,
        construction: EffectConstruction[Self.E, R],
    ) -> Effect[Self.A, Self.E, R]:
        """Await and consume the canonical outcome once when unshared."""
        try:
            var source = _DeferredWaitSource[Self.A, Self.E](
                self.try_clone(), listeners.try_clone()
            )
            return Effect[Self.A, Self.E, R].pending_reason_with_storage[
                _DeferredWaitSource[Self.A, Self.E],
                _DeferredAwaitValueOp[Self.A, Self.E],
                _start_await_value[Self.A, Self.E, R],
            ](construction, source^)
        except error:
            return .construction_refused(construction, error^)
