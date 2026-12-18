"""Typed resource ownership and lexical views.

Views retain the owner's origin. Closing moves the resource into its finalizer;
no reference to the moved resource is exposed by the public API.
"""


from ..core.defect import LibraryDefect
from std.utils.lock import BlockingSpinLock
from std.runtime._asyncrt import create_task
from std.atomic import Atomic
from ..concurrent.deferred import Deferred, SharedExit, DeferredError
from std.builtin.rebind import rebind_var
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.computation import Effect
from ..runtime.poll import (
    PendingOperation,
    RunContext,
    _BlockingJoinableOperation,
    _poll_operation,
    _ContinuationBorrow,
)
from ..runtime.wake import _RunWake, _schedule_resume
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from ..core.outcome import (
    Outcome,
    PrimaryOutcome,
    FailureReason,
    Refusal,
    CleanupFailure,
    CleanupRecord,
    ReadyCleanup,
    CleanupCustody,
    Finalization,
    Defect,
)
from ..memory.storage import (
    PreparedMemory,
    HasMemory,
    MemoryError,
    ErasedLease,
    Reservation,
    SharedSlot,
    SharedErasedLease,
)
from ..memory.admission import TaskAdmissionError


struct ResourceOwner[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Single owner of an acquired value, with no implicit payload copying."""

    var _value: Optional[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self, var value: Self.T):
        self._value = value^

    def is_open(self) -> Bool:
        return Bool(self._value)

    def with_value[
        B: Movable & Deinitable, F: def(Self.T) -> B
    ](self, access: F) -> Optional[B]:
        """Inspect while open; the callback's return cannot borrow its input."""
        if case .some(value) = self._value:
            return access(value)
        return None

    def inspect[
        B: Movable & Deinitable, access: def(Self.T) thin -> B
    ](self) -> Optional[B]:
        """Inspect with a static role, preserving declared pointee origins."""
        if case .some(value) = self._value:
            return access(value)
        return None

    def close_with[
        E: Movable & Deinitable, release: def(var Self.T) thin raises E -> None
    ](mut self) raises E:
        """Consume into a thin release without storing a callback value."""
        if self._value:
            release(self._value.take())

    def close[
        E: Movable & Deinitable, F: def(var Self.T) raises E -> None
    ](mut self, release: F) raises E:
        """Invalidate first, then run one owned release, including on failure.
        """
        if self._value:
            var resource = self._value.take()
            release(resource^)

    def escape(mut self) -> EscapingResourceOwner[Self.T]:
        """Explicitly transfer cleanup authority out of this lexical owner."""
        var value = self._value^
        self._value = None
        return EscapingResourceOwner[Self.T](value^)


struct _ResourceCell[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var value: Optional[Self.T]
    var lock: BlockingSpinLock
    var active: Int
    var retiring: Bool
    var abandoned: Bool
    var interrupt_requested: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self):
        self.value = None
        self.lock = BlockingSpinLock()
        self.active = 0
        self.retiring = False
        self.abandoned = False
        self.interrupt_requested = False


struct _CellGuard[T: Movable & Deinitable, origin: ImmOrigin](Movable):
    """Keep the shared cell owner visible until the standard lock is unlocked.
    """

    var state: Pointer[_ResourceCell[Self.T], MutUnsafeUntrackedOrigin]
    var owner: ImmPointer[SharedSlot[_ResourceCell[Self.T]], Self.origin]
    var token: Int

    def __init__(
        out self,
        state: Pointer[_ResourceCell[Self.T], MutUnsafeUntrackedOrigin],
        owner: ImmPointer[SharedSlot[_ResourceCell[Self.T]], Self.origin],
    ):
        self.state = state
        self.owner = owner
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        state[].lock.lock(self.token)

    def __deinit__(deinit self):
        _ = self.state[].lock.unlock(self.token)
        _ = self.owner[]._unsafe_index


struct _CellPin[T: Movable & Deinitable, origin: ImmOrigin](Movable):
    """Pin immutable payload storage; no lock spans application callbacks."""

    var cell: Pointer[_ResourceCell[Self.T], MutUnsafeUntrackedOrigin]
    var owner: ImmPointer[SharedSlot[_ResourceCell[Self.T]], Self.origin]
    var accepted: Bool

    def __init__(
        out self,
        owner: ImmPointer[SharedSlot[_ResourceCell[Self.T]], Self.origin],
    ):
        self.owner = owner
        self.cell = owner[]._unsafe_mut_pointer()
        var gate = _CellGuard(self.cell, owner)
        self.accepted = (
            not self.cell[].retiring
            and self.cell[].active >= 0
            and Bool(self.cell[].value)
        )
        if self.accepted:
            self.cell[].active += 1
        _ = gate^

    def __deinit__(deinit self):
        if self.accepted:
            var gate = _CellGuard(self.cell, self.owner)
            self.cell[].active -= 1
            var abandoned: Optional[Self.T] = None
            if (
                self.cell[].active == 0
                and self.cell[].abandoned
                and self.cell[].value
            ):
                abandoned = self.cell[].value.take()
            _ = gate^
            _ = abandoned^
        _ = self.owner[].value().active


struct _CellCheckout[T: Movable & Deinitable, origin: ImmOrigin](Movable):
    """Move mutable state out under the gate, restore it after unlocked work."""

    var cell: Pointer[_ResourceCell[Self.T], MutUnsafeUntrackedOrigin]
    var owner: ImmPointer[SharedSlot[_ResourceCell[Self.T]], Self.origin]
    var value: Optional[Self.T]
    var retired: Bool

    def __init__(
        out self,
        owner: ImmPointer[SharedSlot[_ResourceCell[Self.T]], Self.origin],
        allow_retired: Bool = False,
    ):
        self.owner = owner
        self.cell = owner[]._unsafe_mut_pointer()
        self.value = None
        var gate = _CellGuard(self.cell, owner)
        self.retired = self.cell[].retiring
        if (
            self.cell[].active == 0
            and (allow_retired or not self.retired)
            and self.cell[].value
        ):
            self.cell[].active = -1
            self.value = self.cell[].value.take()
        _ = gate^

    def __deinit__(deinit self):
        if self.value:
            var gate = _CellGuard(self.cell, self.owner)
            self.cell[].active = 0
            if not self.cell[].abandoned:
                self.cell[].value = self.value.take()
            _ = gate^
        # An abandoned checked-out value is destroyed after unlocking.
        _ = self.value^
        _ = self.owner[].value().active


struct ResourceView[T: Movable & Deinitable, origin: Origin](Movable):
    """Retained invalidatable cell; access returns None after scope cleanup."""

    var _cell: SharedSlot[_ResourceCell[Self.T]]
    var _scope: Pointer[UInt8, Self.origin]
    var _memory: PreparedMemory

    def __init__(
        out self,
        var cell: SharedSlot[_ResourceCell[Self.T]],
        anchor: Pointer[UInt8, Self.origin],
        var memory: PreparedMemory,
    ):
        self._cell = cell^
        self._scope = anchor
        self._memory = memory^

    def into_owned(deinit self) -> ResourceValue[Self.T]:
        """Retain invalidatable storage, without extending scope cleanup authority.
        """
        require_owned_capture[Self.T]()
        var cell, anchor, memory = self^._take_parts()
        _ = anchor
        return ResourceValue[Self.T](unsafe_cell=cell^, unsafe_memory=memory^)

    def _take_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_ResourceCell[Self.T]],
        Pointer[UInt8, Self.origin],
        PreparedMemory,
    ]:
        return self._cell^, self._scope, self._memory^

    def with_value[
        B: Movable & Deinitable, F: def(Self.T) -> B
    ](self, access: F) -> Optional[B]:
        var pin = _CellPin(Pointer(to=self._cell))
        if not pin.accepted:
            return None
        var result = access(pin.cell[].value.value())
        _ = pin^
        return result^


struct ResourceValue[T: Movable & Deinitable](HasMemory, UnsafeAuditedCapture):
    """Owning invalidatable observation of a scope-owned resource."""

    var _unsafe_cell: SharedSlot[_ResourceCell[Self.T]]
    var _memory: PreparedMemory

    def __init__(
        out self,
        *,
        var unsafe_cell: SharedSlot[_ResourceCell[Self.T]],
        var unsafe_memory: PreparedMemory,
    ):
        # Only a typed scope admission/ResourceView conversion supplies this
        # globally owned T. The cell alone retains no parent R or scope borrow.
        self._unsafe_cell = unsafe_cell^
        self._memory = unsafe_memory^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def memory(ref self) -> ref[self] PreparedMemory:
        return self._memory

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_cell=self._unsafe_cell.try_clone(),
            unsafe_memory=self._memory.try_clone(),
        )

    def is_open(self) -> Bool:
        var cell = self._unsafe_cell._unsafe_mut_pointer()
        var gate = _CellGuard(cell, Pointer(to=self._unsafe_cell))
        var opened = not cell[].retiring and Bool(cell[].value)
        _ = gate^
        return opened

    def access[
        C: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        read: def(C, Self.T) thin -> A,
        on_memory: def(MemoryError) thin -> E,
    ](self, var capture: C, mut construction: PreparedMemory) -> Effect[
        A, E, R
    ]:
        from .resource import resource_access

        return resource_access[Self.T, C, A, E, R, read, on_memory](
            self, capture^, construction
        )

    def with_value[
        B: Movable & Deinitable, F: def(Self.T) -> B
    ](self, access: F) -> Optional[B]:
        var pin = _CellPin(Pointer(to=self._unsafe_cell))
        if not pin.accepted:
            return None
        var result = access(pin.cell[].value.value())
        _ = pin^
        return result^


struct EscapingResourceOwner[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Explicit owning transfer; unlike a view, this value may escape a scope.
    """

    var _value: Optional[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self, var value: Optional[Self.T]):
        self._value = value^

    def is_open(self) -> Bool:
        return Bool(self._value)

    def close[
        E: Movable & Deinitable, F: def(var Self.T) raises E -> None
    ](mut self, release: F) raises E:
        if self._value:
            var resource = self._value.take()
            release(resource^)


comptime _FinalizerPointer = Pointer[UInt8, MutUnsafeUntrackedOrigin]


struct _Registration[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var storage: ErasedLease
    var poll: def(
        _FinalizerPointer, PrimaryOutcome[Self.E], mut RunContext
    ) thin -> Optional[Outcome[NoneType, FailureReason[Self.E]]]
    var lose: Optional[
        def(_FinalizerPointer) thin -> Optional[FailureReason[Self.E]]
    ]
    var interrupt: Optional[def(_FinalizerPointer, Int) thin -> None]
    var previous: Optional[ErasedLease]
    var cleanup: Optional[Reservation[CleanupRecord[Self.E]]]
    var tag_header: Int
    var tag_index: Int

    def __init__(
        out self,
        var storage: ErasedLease,
        poll: def(
            _FinalizerPointer, PrimaryOutcome[Self.E], mut RunContext
        ) thin -> Optional[Outcome[NoneType, FailureReason[Self.E]]],
        lose: Optional[
            def(_FinalizerPointer) thin -> Optional[FailureReason[Self.E]]
        ],
        interrupt: Optional[def(_FinalizerPointer, Int) thin -> None],
        var previous: Optional[ErasedLease],
        var cleanup: Optional[Reservation[CleanupRecord[Self.E]]],
        *,
        tag_header: Int = 0,
        tag_index: Int = -1,
    ):
        self.storage = storage^
        self.poll = poll
        self.lose = lose
        self.interrupt = interrupt
        self.previous = previous^
        self.cleanup = cleanup^
        self.tag_header = tag_header
        self.tag_index = tag_index

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


struct _CleanupPollContext[saved_origin: MutOrigin, current_origin: MutOrigin](
    Movable
):
    var saved: MutPointer[RunContext, Self.saved_origin]
    var current: MutPointer[RunContext, Self.current_origin]
    var old_wake: Optional[_RunWake]
    var swapped: Bool
    var frontier: _ContinuationBorrow

    def __init__(
        out self,
        saved: MutPointer[RunContext, Self.saved_origin],
        current: MutPointer[RunContext, Self.current_origin],
    ):
        self.frontier = _ContinuationBorrow(saved[], current[])
        self.saved = saved
        self.current = current
        self.old_wake = None
        self.swapped = False
        saved[].mask_depth = max(saved[].mask_depth, 1)
        saved[]._wake_armed = False
        if current[]._wake:
            if saved[]._wake:
                self.old_wake = saved[]._wake.take()
            saved[]._wake = current[]._wake.take()
            self.swapped = True

    def context(ref self) -> ref[Self.saved_origin] RunContext:
        return self.saved[]

    def __deinit__(deinit self):
        _ = self.frontier^
        if self.swapped:
            if self.saved[]._wake:
                self.current[]._wake = self.saved[]._wake.take()
            self.saved[]._wake = self.old_wake^
        self.current[]._wake_armed = (
            self.current[]._wake_armed or self.saved[]._wake_armed
        )


struct _ChildPollReadiness[saved_origin: MutOrigin, current_origin: MutOrigin](
    Movable
):
    var saved: MutPointer[RunContext, Self.saved_origin]
    var current: MutPointer[RunContext, Self.current_origin]
    var old_wake: Optional[_RunWake]
    var owns_cancellation: Bool
    var observes_cancellation: Bool
    var swapped: Bool

    def __init__(
        out self,
        saved: MutPointer[RunContext, Self.saved_origin],
        current: MutPointer[RunContext, Self.current_origin],
    ):
        self.saved = saved
        self.current = current
        self.old_wake = None
        self.owns_cancellation = saved[]._owns_wake_cancellation
        self.observes_cancellation = saved[]._observes_wake_cancellation
        self.swapped = Bool(current[]._wake)
        if not self.swapped:
            return
        if saved[]._wake:
            if (
                self.observes_cancellation
                and saved[]._wake.value().cancellation_requested()
            ):
                saved[].cancellation_requested = True
            self.old_wake = saved[]._wake.take()
        # The lent channel supplies readiness only; cancellation retains the
        # child's admitted token, upstream links, and already requested state.
        saved[]._wake = current[]._wake.take()
        saved[]._owns_wake_cancellation = False
        saved[]._observes_wake_cancellation = False

    def __deinit__(deinit self):
        if not self.swapped:
            return
        if self.saved[]._wake:
            self.current[]._wake = self.saved[]._wake.take()
        self.saved[]._wake = self.old_wake^
        self.saved[]._owns_wake_cancellation = self.owns_cancellation
        self.saved[]._observes_wake_cancellation = self.observes_cancellation
        self.current[]._wake_armed = (
            self.current[]._wake_armed or self.saved[]._wake_armed
        )


struct _Finalizer[T: Movable & Deinitable, F: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var cell: SharedSlot[_ResourceCell[Self.T]]
    var release: Self.F
    var cleanup_context: Optional[RunContext]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.F]()

    def __init__(
        out self,
        var cell: SharedSlot[_ResourceCell[Self.T]],
        var release: Self.F,
        var cleanup_context: Optional[RunContext] = None,
    ):
        self.cell = cell^
        self.release = release^
        self.cleanup_context = cleanup_context^

    def __deinit__(deinit self):
        var cell = self.cell._unsafe_mut_pointer()
        var gate = _CellGuard(cell, Pointer(to=self.cell))
        cell[].retiring = True
        cell[].abandoned = True
        var abandoned: Optional[Self.T] = None
        if cell[].active == 0 and cell[].value:
            abandoned = cell[].value.take()
        _ = gate^
        _ = abandoned^

    def begin_take(self) -> Tuple[Bool, Optional[Self.T]]:
        var cell = self.cell._unsafe_mut_pointer()
        var gate = _CellGuard(cell, Pointer(to=self.cell))
        cell[].retiring = True
        var owned: Optional[Self.T] = None
        var ready = cell[].active == 0
        if ready and cell[].value:
            owned = cell[].value.take()
        _ = gate^
        return ready, owned^


def _invoke_finalizer[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    F: Movable & Deinitable,
    invoke: def(F, var T, PrimaryOutcome[E]) thin raises FailureReason[
        E
    ] -> None,
](
    address: _FinalizerPointer,
    primary: PrimaryOutcome[E],
    mut context: RunContext,
) -> Optional[Outcome[NoneType, FailureReason[E]]]:
    # Constructor-paired callback: this storage contains exactly this typed
    # finalizer. Its owner remains held until the callback completes.
    var pointer = address.unsafe_bitcast[_Finalizer[T, F]]()
    var ready, owned = pointer[].begin_take()
    if not ready:
        return None
    if owned:
        try:
            invoke(pointer[].release, owned.take(), primary)
        except reason:
            return Outcome[NoneType, FailureReason[E]].failure(reason^)
    return Outcome[NoneType, FailureReason[E]].success(None)


def _poll_finalizer[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    Op: PendingOperation,
    release: def(var T, PrimaryOutcome[E]) thin -> Op,
](
    address: _FinalizerPointer,
    primary: PrimaryOutcome[E],
    mut context: RunContext,
) -> Optional[Outcome[NoneType, FailureReason[E]]]:
    var pointer = address.unsafe_bitcast[_Finalizer[T, Optional[Op]]]()
    if not pointer[].release:
        var ready, value = pointer[].begin_take()
        if not ready:
            return None
        if not value:
            return Outcome[NoneType, FailureReason[E]].success(None)
        pointer[].release = release(value.take(), primary)
    if pointer[].cleanup_context:
        var protected = _CleanupPollContext(
            Pointer(to=pointer[].cleanup_context.value()), Pointer(to=context)
        )
        var ready = _poll_operation(
            pointer[].release.value(), protected.context()
        )
        _ = protected^
        return rebind_var[Optional[Outcome[NoneType, FailureReason[E]]]](ready^)
    return rebind_var[Optional[Outcome[NoneType, FailureReason[E]]]](
        _poll_operation(pointer[].release.value(), context)
    )


def _lose_finalizer[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    Op: PendingOperation,
](address: _FinalizerPointer) -> Optional[FailureReason[E]]:
    var pointer = address.unsafe_bitcast[_Finalizer[T, Optional[Op]]]()
    if case .some(ref operation) = pointer[].release:
        return rebind_var[FailureReason[E]](operation.settle_driver_loss())
    return FailureReason[E].defected(
        Defect.library(LibraryDefect.ScopeCloseDriverDropped)
    )


@fieldwise_init
struct _OwnedCompletion[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var deferred: Deferred[Self.A, Self.E]
    var observed: Atomic[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


struct _ChildCompletion[Op: PendingOperation](Movable, UnsafeAuditedCapture):
    var _unsafe_owner: SharedErasedLease
    var _unsafe_publish: def(
        _FinalizerPointer, var Outcome[Self.Op.A, Self.Op.E]
    ) thin -> None
    var _unsafe_consume: def(
        _FinalizerPointer, Bool
    ) thin raises DeferredError -> Optional[Outcome[Self.Op.A, Self.Op.E]]

    def __init__(
        out self,
        *,
        var unsafe_owner: SharedErasedLease,
        unsafe_publish: def(
            _FinalizerPointer, var Outcome[Self.Op.A, Self.Op.E]
        ) thin -> None,
        unsafe_consume: def(
            _FinalizerPointer, Bool
        ) thin raises DeferredError -> Optional[Outcome[Self.Op.A, Self.Op.E]],
    ):
        self._unsafe_owner = unsafe_owner^
        self._unsafe_publish = unsafe_publish
        self._unsafe_consume = unsafe_consume

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.Op.E]()


def _publish_owned_child[
    Op: PendingOperation, E: Movable & Deinitable
](address: _FinalizerPointer, var outcome: Outcome[Op.A, Op.E],):
    comptime assert (
        Op.E == FailureReason[E]
    ), "completion error must match domain"
    var pointer = address.unsafe_bitcast[_OwnedCompletion[Op.A, E]]()
    _ = pointer[].deferred.publish_now(
        rebind_var[Outcome[Op.A, FailureReason[E]]](outcome^)
    )


def _consume_owned_child[
    Op: PendingOperation, E: Movable & Deinitable
](
    address: _FinalizerPointer,
    cleanup: Bool,
) raises DeferredError -> Optional[
    Outcome[Op.A, Op.E]
]:
    comptime assert (
        Op.E == FailureReason[E]
    ), "completion error must match domain"
    var pointer = address.unsafe_bitcast[_OwnedCompletion[Op.A, E]]()
    if cleanup and pointer[].observed.load() != 0:
        return None
    try:
        var outcome = pointer[].deferred.try_take_owned()
        if outcome:
            pointer[].observed.store(1)
        return rebind_var[Optional[Outcome[Op.A, Op.E]]](outcome^)
    except error:
        if cleanup and (
            error.code == DeferredError.Shared
            or error.code == DeferredError.Consumed
        ):
            return None
        raise error^


struct _Child[Op: PendingOperation](Movable, UnsafeAuditedCapture):
    var operation: Self.Op
    var context: RunContext
    var observed: Bool
    var completion: Optional[_ChildCompletion[Self.Op]]

    def __init__(
        out self,
        var operation: Self.Op,
        var context: RunContext,
        observed: Bool,
    ):
        self.operation = operation^
        self.context = context^
        self.observed = observed
        self.completion = None

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.Op.E]()

    def __deinit__(deinit self):
        if not self.observed:
            var reason = self.operation.settle_driver_loss()
            if self.completion:
                ref completion = self.completion.value()
                completion._unsafe_publish(
                    completion._unsafe_owner._unsafe_data(),
                    Outcome[Self.Op.A, Self.Op.E].failure(reason^),
                )
            else:
                _ = reason^

    def poll(mut self) -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        if self.observed:
            return None
        if self.context.interrupted():
            var self_wake = Int(
                self.context._wake.value()._owner._unsafe_mut_pointer()
            ) if self.context._wake else 0
            self.request_interrupt(self_wake)
        self.context._wake_armed = False
        var result = _poll_operation(self.operation, self.context)
        self.observed = Bool(result)
        if result and self.completion:
            ref completion = self.completion.value()
            completion._unsafe_publish(
                completion._unsafe_owner._unsafe_data(), result.take()
            )
            return None
        return result^

    def request_interrupt(mut self, suppress_wake_cell: Int = 0):
        if not self.observed and not self.context.cancellation_requested:
            if suppress_wake_cell != 0 and self.context._wake:
                if (
                    Int(self.context._wake.value()._owner._unsafe_mut_pointer())
                    == suppress_wake_cell
                ):
                    self.context._cancellation_forward = None
            self.context.request_cancel()
            self.operation.request_interrupt()


@fieldwise_init
struct ScopedFiber[Op: PendingOperation, origin: Origin](Movable):
    """Lexical control over one scope-owned child and its single outcome."""

    var _view: ResourceView[_Child[Self.Op], Self.origin]

    def _unsafe_into_owned[
        E: Movable & Deinitable
    ](deinit self, var completion: SharedErasedLease) -> OwnedFiber[Self.Op, E]:
        var cell, anchor, memory = self._view^._take_parts()
        _ = anchor
        _ = memory^
        return OwnedFiber[Self.Op, E](
            unsafe_cell=cell^, unsafe_completion=completion^
        )

    def _poll_join[
        blocking: Bool = False
    ](mut self, mut context: RunContext) -> Tuple[
        Bool,
        Optional[Outcome[Self.Op.A, Self.Op.E]],
    ]:
        var checked = _CellCheckout(Pointer(to=self._view._cell))
        if not checked.value:
            return checked.retired, None
        var state = Pointer(to=checked.value.value())
        var gate = _CellGuard(checked.cell, Pointer(to=self._view._cell))
        var interrupt = checked.cell[].interrupt_requested
        _ = gate^
        if interrupt:
            state[].request_interrupt()
        var result = state[].poll()
        var settled = state[].observed
        if not settled:
            context._inherit_readiness(state[].context)
            comptime if blocking and conforms_to(
                Self.Op, _BlockingJoinableOperation
            ):
                # Native providers may require donation from their supported
                # wait. The child is checked out; no cell gate is held here.
                state[].operation._wait_for_completion()
        _ = checked^
        return settled, result^

    def poll(mut self) -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        var context = RunContext()
        return self.poll(context)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        """Poll the child and forward readiness to the enclosing run context."""
        var _, result = self._poll_join(context)
        return result^

    def join(mut self) -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        """Synchronously observe through the supported native Task.wait bridge.

        Task.wait blocks its calling thread. Pending polling yields to the
        upstream queue; no arbitrary worker-donation guarantee is implied.
        The lexical scope and this borrowed fiber stay live through the wait.
        """
        var context = RunContext()
        var settled, result = self._poll_join[True](context)
        if settled:
            return result^
        var output: Optional[Optional[Outcome[Self.Op.A, Self.Op.E]]] = None
        var task = create_task(_join_scoped_fiber(self, output))
        _ = task.wait()
        return output.take()

    def request_interrupt(mut self):
        var checked = _CellCheckout(Pointer(to=self._view._cell))
        var gate = _CellGuard(checked.cell, Pointer(to=self._view._cell))
        checked.cell[].interrupt_requested = True
        _ = gate^
        if checked.value:
            checked.value.value().request_interrupt()
        _ = checked^

    def interrupt_and_join(mut self) -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        """Request interruption and wait for the accepted child to settle."""
        self.request_interrupt()
        return self.join()


struct OwnedFiber[Op: PendingOperation, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Owning completion observation; no parent environment/provider borrow."""

    var _unsafe_cell: SharedSlot[_ResourceCell[_Child[Self.Op]]]
    var _unsafe_completion: SharedErasedLease

    def __init__(
        out self,
        *,
        var unsafe_cell: SharedSlot[_ResourceCell[_Child[Self.Op]]],
        var unsafe_completion: SharedErasedLease,
    ):
        # ScopeOwner.fork_owned pairs Op.E=FailureReason[E] and both owners.
        self._unsafe_cell = unsafe_cell^
        self._unsafe_completion = unsafe_completion^

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.Op.E == FailureReason[Self.E]
        ), "owned fiber error must match domain"
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.Op.E]()
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_cell=self._unsafe_cell.try_clone(),
            unsafe_completion=self._unsafe_completion.try_clone(),
        )

    def poll(
        mut self, mut context: RunContext
    ) raises DeferredError -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        var checked = _CellCheckout(Pointer(to=self._unsafe_cell))
        if checked.value:
            var state = Pointer(to=checked.value.value())
            var gate = _CellGuard(checked.cell, Pointer(to=self._unsafe_cell))
            var interrupt = checked.cell[].interrupt_requested
            _ = gate^
            if interrupt:
                state[].request_interrupt()
            _ = state[].poll()
            if not state[].observed:
                context._inherit_readiness(state[].context)
        _ = checked^
        return _consume_owned_child[Self.Op, Self.E](
            self._unsafe_completion._unsafe_data(), False
        )

    def poll(
        mut self,
    ) raises DeferredError -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        var context = RunContext()
        return self.poll(context)

    def await_exit_shared(
        mut self, mut context: RunContext
    ) raises DeferredError -> Optional[SharedExit[Self.Op.A, Self.E]]:
        var checked = _CellCheckout(Pointer(to=self._unsafe_cell))
        if checked.value:
            var state = Pointer(to=checked.value.value())
            var gate = _CellGuard(checked.cell, Pointer(to=self._unsafe_cell))
            var interrupt = checked.cell[].interrupt_requested
            _ = gate^
            if interrupt:
                state[].request_interrupt()
            _ = state[].poll()
            if not state[].observed:
                context._inherit_readiness(state[].context)
        _ = checked^
        var pointer = self._unsafe_completion._unsafe_data().unsafe_bitcast[
            _OwnedCompletion[Self.Op.A, Self.E]
        ]()
        var shared = pointer[].deferred.try_share()
        if shared:
            pointer[].observed.store(1)
        return shared^

    def join(
        mut self,
    ) raises DeferredError -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        """Block on a native cooperative observer, preserving the full result.

        Native coroutine/task internals keep their upstream allocation boundary.
        This explicit observation adds no executor and no Effect-owned worker.
        """
        var context = RunContext()
        var result = self.poll(context)
        if result:
            return result^
        var output: Optional[
            Outcome[Optional[Outcome[Self.Op.A, Self.Op.E]], DeferredError]
        ] = None
        var task = create_task(_join_owned_fiber(self, output))
        _ = task.wait()
        var joined = output.take()
        return joined^.take()

    def request_interrupt(mut self):
        var checked = _CellCheckout(Pointer(to=self._unsafe_cell))
        var gate = _CellGuard(checked.cell, Pointer(to=self._unsafe_cell))
        checked.cell[].interrupt_requested = True
        _ = gate^
        if checked.value:
            checked.value.value().request_interrupt()
        _ = checked^

    def interrupt_and_join(
        mut self,
    ) raises DeferredError -> Optional[Outcome[Self.Op.A, Self.Op.E]]:
        self.request_interrupt()
        return self.join()


__async def _join_scoped_fiber[
    Op: PendingOperation, origin: Origin
](
    mut fiber: ScopedFiber[Op, origin],
    mut output: Optional[Optional[Outcome[Op.A, Op.E]]],
) -> NoneType:
    var context = RunContext()
    while True:
        var settled, result = fiber._poll_join[True](context)
        if settled:
            output = Optional(result^)
            return None
        # No new wake alias is admitted here and no parent's single-waiter
        # channel is stolen. Unsupported readiness falls back to native yield.
        _suspend_async(_schedule_resume)


__async def _join_owned_fiber[
    Op: PendingOperation, E: Movable & Deinitable
](
    mut fiber: OwnedFiber[Op, E],
    mut output: Optional[Outcome[Optional[Outcome[Op.A, Op.E]], DeferredError]],
) -> NoneType:
    comptime Result = Outcome[Optional[Outcome[Op.A, Op.E]], DeferredError]
    var context = RunContext()
    while True:
        var result: Optional[Outcome[Op.A, Op.E]]
        try:
            result = fiber.poll(context)
        except error:
            output = Result.failure(error^)
            return None
        if result:
            output = Result.success(result^)
            return None
        var checked = _CellCheckout(Pointer(to=fiber._unsafe_cell))
        if checked.value:
            comptime if conforms_to(Op, _BlockingJoinableOperation):
                checked.value.value().operation._wait_for_completion()
        _ = checked^
        _suspend_async(_schedule_resume)


def _interrupt_child[
    Op: PendingOperation
](address: _FinalizerPointer, suppress_wake_cell: Int):
    var owner = address.unsafe_bitcast[_Finalizer[_Child[Op], NoneType]]()
    var checked = _CellCheckout(Pointer(to=owner[].cell), allow_retired=True)
    var gate = _CellGuard(checked.cell, Pointer(to=owner[].cell))
    checked.cell[].interrupt_requested = True
    _ = gate^
    if checked.value:
        checked.value.value().request_interrupt(suppress_wake_cell)
    _ = checked^


def _poll_child[
    E: Movable & Deinitable, Op: PendingOperation
](
    address: _FinalizerPointer,
    primary: PrimaryOutcome[E],
    mut context: RunContext,
) -> Optional[Outcome[NoneType, FailureReason[E]]]:
    var owner = address.unsafe_bitcast[_Finalizer[_Child[Op], NoneType]]()
    var checked = _CellCheckout(Pointer(to=owner[].cell), allow_retired=True)
    if not checked.value:
        return None
    var child = Pointer(to=checked.value.value())
    var gate = _CellGuard(checked.cell, Pointer(to=owner[].cell))
    var interrupt = checked.cell[].interrupt_requested
    _ = gate^
    if interrupt:
        child[].request_interrupt()
    var result: Optional[Outcome[Op.A, Op.E]] = None
    if not child[].observed:
        var readiness = _ChildPollReadiness(
            Pointer(to=child[].context), Pointer(to=context)
        )
        result = child[].poll()
        _ = readiness^
    if child[].observed and child[].completion:
        ref completion = child[].completion.value()
        try:
            result = completion._unsafe_consume(
                completion._unsafe_owner._unsafe_data(), True
            )
        except:
            return Outcome[NoneType, FailureReason[E]].failure(
                FailureReason[E].defected(
                    Defect.library(
                        LibraryDefect.ScopeChildCompletionUnavailable
                    )
                )
            )
    var settled = child[].observed
    _ = checked^
    if not result:
        if settled:
            return Outcome[NoneType, FailureReason[E]].success(None)
        return None
    try:
        _ = result.take().take()
    except error:
        var reason = rebind_var[FailureReason[E]](error^)
        if not reason.is_interrupted():
            return Outcome[NoneType, FailureReason[E]].failure(reason^)
    return Outcome[NoneType, FailureReason[E]].success(None)


def _lose_child[
    E: Movable & Deinitable, Op: PendingOperation
](address: _FinalizerPointer,) -> Optional[FailureReason[E]]:
    var owner = address.unsafe_bitcast[_Finalizer[_Child[Op], NoneType]]()
    var ready, child = owner[].begin_take()
    if not ready:
        return FailureReason[E].defected(
            Defect.library(LibraryDefect.ScopeCloseDriverDropped)
        )
    if case .some(var state) = child^:
        if state.completion:
            if not state.observed:
                var reason = state.operation.settle_driver_loss()
                ref completion = state.completion.value()
                completion._unsafe_publish(
                    completion._unsafe_owner._unsafe_data(),
                    Outcome[Op.A, Op.E].failure(reason^),
                )
                state.observed = True
            ref completion = state.completion.value()
            try:
                var outcome = completion._unsafe_consume(
                    completion._unsafe_owner._unsafe_data(), True
                )
                if outcome:
                    try:
                        _ = outcome.take().take()
                    except error:
                        var reason = rebind_var[FailureReason[E]](error^)
                        if not reason.is_interrupted():
                            return reason^
            except:
                return FailureReason[E].defected(
                    Defect.library(
                        LibraryDefect.ScopeChildCompletionUnavailable
                    )
                )
        elif not state.observed:
            return rebind_var[FailureReason[E]](
                state.operation.settle_driver_loss()
            )

    return None


def _domain_release[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    F: def(var T) raises E -> None,
](release: F, var value: T, primary: PrimaryOutcome[E]) raises FailureReason[E]:
    try:
        release(value^)
    except error:
        raise FailureReason[E].expected(error^)


def _reason_release[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    F: def(var T) raises FailureReason[E] -> None,
](release: F, var value: T, primary: PrimaryOutcome[E]) raises FailureReason[E]:
    release(value^)


def _outcome_release[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    F: def(var T, PrimaryOutcome[E]) raises FailureReason[E] -> None,
](release: F, var value: T, primary: PrimaryOutcome[E]) raises FailureReason[E]:
    release(value^, primary)


struct _ScopeWaitRecord(Movable):
    var handle: Optional[AnyCoroutine]
    var next: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var previous: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var wake: Optional[_RunWake]
    var linked: Bool

    def __init__(out self):
        self.handle = None
        self.next = None
        self.previous = None
        self.wake = None
        self.linked = False


struct _ScopeMetadata[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var lock: BlockingSpinLock
    var memory: PreparedMemory
    var resource_memory: PreparedMemory
    var registration_memory: Optional[PreparedMemory]
    var cleanup_context: Optional[RunContext]
    var head: Optional[ErasedLease]
    var children: Optional[ErasedLease]
    var report: Optional[ScopeFinalization[Self.E]]
    var phase: Int
    var busy: Bool
    var close_started: Bool
    var loss_requested: Bool
    var close_wake: Optional[_RunWake]
    var capacity: Int
    var registered: Int
    var reserved: Int
    var status: Int
    var waiters: Optional[Pointer[_ScopeWaitRecord, MutUnsafeUntrackedOrigin]]

    def __init__(
        out self,
        var memory: PreparedMemory,
        capacity: Int,
        var resource_memory: PreparedMemory,
    ):
        self.lock = BlockingSpinLock()
        self.memory = memory^
        self.resource_memory = resource_memory^
        self.registration_memory = None
        self.cleanup_context = None
        self.head = None
        self.children = None
        self.report = None
        self.phase = 0
        self.busy = False
        self.close_started = False
        self.loss_requested = False
        self.close_wake = None
        self.capacity = capacity
        self.registered = 0
        self.reserved = 0
        self.status = 1
        self.waiters = None

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __deinit__(deinit self):
        ScopeOwner[Self.E]._interrupt_children(self.children)
        while self.children:
            var entry = self.children.take()
            var pointer = entry._unsafe_data().unsafe_bitcast[
                _Registration[Self.E]
            ]()
            if pointer[].previous:
                self.children = pointer[].previous.take()
            _ = entry^
        while self.head:
            var entry = self.head.take()
            var pointer = entry._unsafe_data().unsafe_bitcast[
                _Registration[Self.E]
            ]()
            if pointer[].previous:
                self.head = pointer[].previous.take()
            _ = entry^


struct _ScopeMetadataGate[E: Movable & Deinitable, origin: ImmOrigin](Movable):
    var state: Pointer[_ScopeMetadata[Self.E], MutUnsafeUntrackedOrigin]
    var owner: ImmPointer[SharedSlot[_ScopeMetadata[Self.E]], Self.origin]
    var token: Int

    def __init__(
        out self,
        owner: ImmPointer[SharedSlot[_ScopeMetadata[Self.E]], Self.origin],
    ):
        self.owner = owner
        self.state = owner[]._unsafe_mut_pointer()
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        self.state[].lock.lock(self.token)

    def __deinit__(deinit self):
        _ = self.state[].lock.unlock(self.token)
        _ = self.owner[]._unsafe_index


comptime _SCOPE_WAIT_BATCH = 16


def _notify_scope_waiters[
    E: Movable & Deinitable
](metadata: SharedSlot[_ScopeMetadata[E]]):
    # Waiters own their record and metadata until unlinking under this gate.
    # Resume scheduling and wake-owner destruction both happen after unlock.
    var wakes = Array[Optional[_RunWake], _SCOPE_WAIT_BATCH]()
    var handles = Array[Optional[AnyCoroutine], _SCOPE_WAIT_BATCH]()
    while True:
        var count = 0
        var more = False
        var gate = _ScopeMetadataGate(Pointer(to=metadata))
        while gate.state[].waiters:
            var record = gate.state[].waiters.take()
            gate.state[].waiters = record[].next
            if case .some(next) = record[].next:
                next[].previous = None
            record[].next = None
            record[].previous = None
            record[].linked = False
            var has_wake = Bool(record[].wake)
            var has_handle = Bool(record[].handle)
            if has_wake:
                wakes[count] = record[].wake.take()
            if has_handle:
                handles[count] = record[].handle.take()
            if has_wake or has_handle:
                count += 1
                if count == _SCOPE_WAIT_BATCH:
                    more = Bool(gate.state[].waiters)
                    break
        _ = gate^
        for index in range(count):
            if wakes[index]:
                var wake = wakes[index].take()
                wake.notify()
                _ = wake^
            if handles[index]:
                var handle = handles[index].take()
                _schedule_resume(handle)
        if not more:
            return


struct _AbandonMetadataSettlement[E: Movable & Deinitable, origin: ImmOrigin](
    Movable
):
    var owner: ImmPointer[SharedSlot[_ScopeMetadata[Self.E]], Self.origin]

    def __init__(
        out self,
        owner: ImmPointer[SharedSlot[_ScopeMetadata[Self.E]], Self.origin],
    ):
        self.owner = owner

    def __deinit__(deinit self):
        var gate = _ScopeMetadataGate(self.owner)
        var old: Optional[ScopeFinalization[Self.E]] = None
        if gate.state[].report:
            old = gate.state[].report.take()
        gate.state[].report = ScopeFinalization[Self.E](
            PrimaryOutcome[Self.E].defected(
                Defect.library(LibraryDefect.ScopeOwnerDropped)
            )
        )
        gate.state[].phase = 2
        gate.state[].busy = False
        gate.state[].registered = 0
        gate.state[].status = 2
        _ = gate^
        _notify_scope_waiters(self.owner[])
        _ = old^


def _abandon_metadata_open[
    E: Movable & Deinitable
](metadata: SharedSlot[_ScopeMetadata[E]]):
    var gate = _ScopeMetadataGate(Pointer(to=metadata))
    # A started close already has a drain owner. Its own loss path acknowledges
    # or reports pending release; dropping a lexical owner cannot steal it.
    if gate.state[].phase != 0:
        return
    gate.state[].phase = 1
    gate.state[].busy = True
    var discarded = ScopeOwner[E](suspending_releases=True)
    if gate.state[].head:
        discarded._unsafe_head = gate.state[].head.take()
    if gate.state[].children:
        discarded._unsafe_children = gate.state[].children.take()
    _ = gate^
    var settling = _AbandonMetadataSettlement(Pointer(to=metadata))
    # Resource cells invalidate and accepted child owners settle outside the
    # metadata gate. Abandonment does not execute asynchronous release factories.
    _ = discarded^
    _ = settling^


struct _RegistrationPromise[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var metadata: SharedSlot[_ScopeMetadata[Self.E]]
    var reserved: Bool

    def __init__(
        out self,
        *,
        var unsafe_metadata: SharedSlot[_ScopeMetadata[Self.E]],
        unsafe_reserved: Bool,
    ):
        self.metadata = unsafe_metadata^
        self.reserved = unsafe_reserved

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    @staticmethod
    def reserve(
        metadata: SharedSlot[_ScopeMetadata[Self.E]], allow_closed: Bool = True
    ) raises MemoryError -> Self:
        var retained = metadata.try_clone()
        var gate = _ScopeMetadataGate(Pointer(to=metadata))
        if gate.state[].phase != 0:
            if not allow_closed:
                raise MemoryError(MemoryError.Closed)
            return Self(unsafe_metadata=retained^, unsafe_reserved=False)
        if (
            gate.state[].registered + gate.state[].reserved
            >= gate.state[].capacity
        ):
            raise MemoryError(MemoryError.NoSlot)
        gate.state[].reserved += 1
        return Self(unsafe_metadata=retained^, unsafe_reserved=True)

    def __deinit__(deinit self):
        if self.reserved:
            var gate = _ScopeMetadataGate(Pointer(to=self.metadata))
            gate.state[].reserved -= 1

    def _unsafe_commit[
        *, child: Bool = False
    ](mut self, *, var unsafe_entry: ErasedLease) -> Optional[ErasedLease]:
        var entry = unsafe_entry^
        var gate = _ScopeMetadataGate(Pointer(to=self.metadata))
        if self.reserved:
            gate.state[].reserved -= 1
            self.reserved = False
        if gate.state[].phase != 0:
            return entry^
        var pointer = entry._unsafe_data().unsafe_bitcast[
            _Registration[Self.E]
        ]()
        comptime if child:
            if gate.state[].children:
                pointer[].previous = gate.state[].children.take()
            gate.state[].children = entry^
        else:
            if gate.state[].head:
                pointer[].previous = gate.state[].head.take()
            gate.state[].head = entry^
        gate.state[].registered += 1
        return None


def _poll_metadata_close[
    E: Movable & Deinitable
](
    metadata: SharedSlot[_ScopeMetadata[E]],
    mut context: RunContext,
    allow_suspend: Bool,
) -> Bool:
    var gate = _ScopeMetadataGate(Pointer(to=metadata))
    if gate.state[].phase == 2:
        return True
    if not allow_suspend:
        gate.state[].loss_requested = True
    if gate.state[].busy:
        if not gate.state[].close_wake or (
            context._wake
            and gate.state[]
            .close_wake.value()
            .same_channel(context._wake.value())
        ):
            try:
                context._arm_wake(gate.state[].close_wake)
            except:
                # An unarmed native driver yields before retrying the checkout.
                pass
        return False
    if gate.state[].phase == 0:
        gate.state[].phase = 1
        gate.state[].report = ScopeFinalization[E](
            PrimaryOutcome[E].succeeded()
        )
    gate.state[].busy = True
    var owner = ScopeOwner[E](suspending_releases=True)
    if gate.state[].head:
        owner._unsafe_head = gate.state[].head.take()
    if gate.state[].children:
        owner._unsafe_children = gate.state[].children.take()
    owner._closed = gate.state[].close_started
    var report = gate.state[].report.take()
    var suspend = allow_suspend and not gate.state[].loss_requested
    _ = gate^
    var settled = owner._poll_close(report, context, suspend)
    var publishing = _ScopeMetadataGate(Pointer(to=metadata))
    if not settled and publishing.state[].loss_requested:
        _ = publishing^
        settled = owner._poll_close(report, context, False)
        publishing = _ScopeMetadataGate(Pointer(to=metadata))
    publishing.state[].head = owner._unsafe_head^
    owner._unsafe_head = None
    publishing.state[].children = owner._unsafe_children^
    owner._unsafe_children = None
    publishing.state[].close_started = owner._closed
    publishing.state[].status = 2 if report.has_failures() else 1
    publishing.state[].report = report^
    publishing.state[].busy = False
    var close_wake: Optional[_RunWake] = None
    if publishing.state[].close_wake:
        close_wake = publishing.state[].close_wake.take()
    if settled:
        publishing.state[].phase = 2
        publishing.state[].registered = 0
    _ = publishing^
    if close_wake:
        close_wake.value().notify()
    if settled:
        _notify_scope_waiters(metadata)
    return settled


@fieldwise_init
struct _Admission[
    T: Movable & Deinitable, E: Movable & Deinitable, F: Movable & Deinitable
](Movable):
    var finalizer: Optional[Reservation[_Finalizer[Self.T, Self.F]]]
    var registration: Optional[Reservation[_Registration[Self.E]]]
    var cleanup: Optional[Reservation[CleanupRecord[Self.E]]]
    var cell: Optional[SharedSlot[_ResourceCell[Self.T]]]
    var view: Optional[SharedSlot[_ResourceCell[Self.T]]]
    var promise: Optional[_RegistrationPromise[Self.E]]
    var view_memory: Optional[PreparedMemory]
    var cleanup_context: Optional[RunContext]


def _reserve_metadata_registration[
    E: Movable & Deinitable
](
    metadata: SharedSlot[_ScopeMetadata[E]],
    fallback: PreparedMemory,
) raises MemoryError -> Reservation[_Registration[E]]:
    var gate = _ScopeMetadataGate(Pointer(to=metadata))
    if gate.state[].registration_memory:
        return (
            gate.state[].registration_memory.value().reserve[_Registration[E]]()
        )
    _ = gate^
    return fallback.reserve[_Registration[E]]()


def _prepare_resource[
    T: Movable & Deinitable, E: Movable & Deinitable, F: Movable & Deinitable
](
    scope: ScopeOwner[E],
    memory: PreparedMemory,
    *,
    var unsafe_registration: Optional[Reservation[_Registration[E]]] = None,
) raises MemoryError -> _Admission[T, E, F]:
    require_owned_capture[T]()
    require_owned_capture[F]()
    if not scope._matches_memory(memory):
        raise MemoryError(MemoryError.InvalidLayout)
    var promise: Optional[_RegistrationPromise[E]] = None
    if scope._metadata:
        promise = _RegistrationPromise[E].reserve(scope._metadata.value())
    var finalizer = memory.reserve[_Finalizer[T, F]]()
    var registration: Reservation[_Registration[E]]
    if unsafe_registration:
        registration = unsafe_registration.take()
    elif scope._metadata:
        registration = _reserve_metadata_registration(
            scope._metadata.value(), memory
        )
    else:
        registration = memory.reserve[_Registration[E]]()
    var cleanup_context: Optional[RunContext] = None
    if scope._cleanup_context:
        cleanup_context = scope._cleanup_context.value()._cleanup_context()
    elif scope._metadata and scope._metadata.value().value().cleanup_context:
        cleanup_context = (
            scope._metadata.value()
            .value()
            .cleanup_context.value()
            ._cleanup_context()
        )
    var cleanup: Reservation[CleanupRecord[E]]
    if cleanup_context:
        var selected = cleanup_context.value().cleanup_memory(memory)
        cleanup = selected.reserve[CleanupRecord[E]]()
    else:
        cleanup = memory.reserve[CleanupRecord[E]]()
    var cell_slot = memory.reserve[_ResourceCell[T]]()
    var cell = cell_slot^.initialize(_ResourceCell[T]()).share()
    var view = cell.try_clone()
    var view_memory: PreparedMemory
    if scope._metadata:
        view_memory = scope._metadata.value().value().memory.try_clone()
    elif scope._resource_application_memory:
        view_memory = scope._resource_application_memory.value().try_clone()
    else:
        view_memory = memory.try_clone()
    return _Admission[T, E, F](
        finalizer^,
        registration^,
        cleanup^,
        cell^,
        view^,
        promise^,
        view_memory^,
        cleanup_context^,
    )


trait _StoredCleanupContext(Movable):
    def _admit_cleanup_context(mut self, var context: RunContext):
        ...


@fieldwise_init
struct _StandaloneAdmission[F: Movable & Deinitable, E: Movable & Deinitable](
    Movable
):
    var callback: Optional[Reservation[Self.F]]
    var registration: Optional[Reservation[_Registration[Self.E]]]
    var cleanup: Optional[Reservation[CleanupRecord[Self.E]]]
    var cleanup_context: Optional[RunContext]

    def install(
        mut self,
        var callback: Self.F,
        poll: def(
            _FinalizerPointer, PrimaryOutcome[Self.E], mut RunContext
        ) thin -> Optional[Outcome[NoneType, FailureReason[Self.E]]],
        lose: Optional[
            def(_FinalizerPointer) thin -> Optional[FailureReason[Self.E]]
        ] = None,
    ) -> ErasedLease:
        comptime if conforms_to(Self.F, _StoredCleanupContext):
            if self.cleanup_context:
                callback._admit_cleanup_context(self.cleanup_context.take())
        var slot = self.callback.take()
        var record = self.registration.take()
        return (
            record
            ^.initialize(
                _Registration[Self.E](
                    slot^.initialize(callback^).erase(),
                    poll,
                    lose,
                    None,
                    None,
                    self.cleanup.take(),
                )
            ).erase()
        )


def _prepare_standalone[
    F: Movable & Deinitable, E: Movable & Deinitable
](
    scope: ScopeOwner[E],
    memory: PreparedMemory,
    *,
    var unsafe_registration: Optional[Reservation[_Registration[E]]] = None,
) raises MemoryError -> _StandaloneAdmission[F, E]:
    require_owned_capture[F]()
    if not scope._matches_memory(memory):
        raise MemoryError(MemoryError.InvalidLayout)
    var callback = memory.reserve[F]()
    var registration: Reservation[_Registration[E]]
    if unsafe_registration:
        registration = unsafe_registration.take()
    elif scope._metadata:
        registration = _reserve_metadata_registration(
            scope._metadata.value(), memory
        )
    else:
        registration = memory.reserve[_Registration[E]]()
    var cleanup_context: Optional[RunContext] = None
    if scope._cleanup_context:
        cleanup_context = scope._cleanup_context.value()._cleanup_context()
    elif scope._metadata and scope._metadata.value().value().cleanup_context:
        cleanup_context = (
            scope._metadata.value()
            .value()
            .cleanup_context.value()
            ._cleanup_context()
        )
    var cleanup: Reservation[CleanupRecord[E]]
    if cleanup_context:
        var selected = cleanup_context.value().cleanup_memory(memory)
        cleanup = selected.reserve[CleanupRecord[E]]()
    else:
        cleanup = memory.reserve[CleanupRecord[E]]()
    return _StandaloneAdmission[F, E](
        callback^, registration^, cleanup^, cleanup_context^
    )


struct _StandaloneSync[F: Movable & Deinitable](
    UnsafeAuditedCapture, _StoredCleanupContext
):
    var release: Self.F
    var cleanup_context: Optional[RunContext]

    def __init__(out self, var release: Self.F):
        self.release = release^
        self.cleanup_context = None

    def _admit_cleanup_context(mut self, var context: RunContext):
        self.cleanup_context = context^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()


def _poll_standalone_sync[
    E: Movable & Deinitable,
    F: def(PrimaryOutcome[E]) raises FailureReason[E] -> None,
](
    address: _FinalizerPointer,
    primary: PrimaryOutcome[E],
    mut context: RunContext,
) -> Optional[Outcome[NoneType, FailureReason[E]]]:
    var pointer = address.unsafe_bitcast[_StandaloneSync[F]]()
    try:
        pointer[].release(primary)
        return Outcome[NoneType, FailureReason[E]].success(None)
    except reason:
        return Outcome[NoneType, FailureReason[E]].failure(reason^)


struct _StandaloneRelease[C: Movable & Deinitable, Op: PendingOperation](
    UnsafeAuditedCapture, _StoredCleanupContext
):
    var capture: Self.C
    var operation: Optional[Self.Op]
    var cleanup_context: Optional[RunContext]

    def __init__(
        out self, var capture: Self.C, var operation: Optional[Self.Op]
    ):
        self.capture = capture^
        self.operation = operation^
        self.cleanup_context = None

    def _admit_cleanup_context(mut self, var context: RunContext):
        self.cleanup_context = context^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.Op]()


def _poll_standalone_release[
    E: Movable & Deinitable,
    C: Movable & Deinitable,
    Op: PendingOperation,
    make: def(C, PrimaryOutcome[E]) thin -> Op,
](
    address: _FinalizerPointer,
    primary: PrimaryOutcome[E],
    mut context: RunContext,
) -> Optional[Outcome[NoneType, FailureReason[E]]]:
    comptime assert Op.A == NoneType, "release result must be None"
    comptime assert Op.E == FailureReason[E], "release error must match domain"
    var pointer = address.unsafe_bitcast[_StandaloneRelease[C, Op]]()
    if not pointer[].operation:
        pointer[].operation = make(pointer[].capture, primary)
    if pointer[].cleanup_context:
        var protected = _CleanupPollContext(
            Pointer(to=pointer[].cleanup_context.value()), Pointer(to=context)
        )
        var ready = _poll_operation(
            pointer[].operation.value(), protected.context()
        )
        _ = protected^
        return rebind_var[Optional[Outcome[NoneType, FailureReason[E]]]](ready^)
    return rebind_var[Optional[Outcome[NoneType, FailureReason[E]]]](
        _poll_operation(pointer[].operation.value(), context)
    )


def _lose_standalone_release[
    E: Movable & Deinitable, C: Movable & Deinitable, Op: PendingOperation
](address: _FinalizerPointer,) -> Optional[FailureReason[E]]:
    comptime assert Op.A == NoneType, "release result must be None"
    comptime assert Op.E == FailureReason[E], "release error must match domain"
    var pointer = address.unsafe_bitcast[_StandaloneRelease[C, Op]]()
    if pointer[].operation:
        return rebind_var[FailureReason[E]](
            pointer[].operation.value().settle_driver_loss()
        )
    return FailureReason[E].defected(
        Defect.library(LibraryDefect.ScopeCloseDriverDropped)
    )


def _remove_child_registration[
    E: Movable & Deinitable
](mut head: Optional[ErasedLease], header: Int, index: Int) -> Optional[
    ErasedLease
]:
    # Caller owns the unique list or holds its metadata gate. Every traversed
    # link remains retained by that head until the selected owner is detached.
    var link = Pointer(to=head)
    while link[]:
        var pointer = (
            link[].value()._unsafe_data().unsafe_bitcast[_Registration[E]]()
        )
        if pointer[].tag_header == header and pointer[].tag_index == index:
            var retired = link[].take()
            if pointer[].previous:
                link[] = pointer[].previous.take()
            return retired^
        link = Pointer(to=pointer[].previous)
    return None


@fieldwise_init
struct _PreparedOwnedChild[Op: PendingOperation, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Admitted child storage; no callback, dispatch or registration yet.

    Unique-owner construction is internal: its caller keeps that same scope
    alive through commit. Shared metadata promises retain their own authority.
    """

    var completion: SharedErasedLease
    var observer: SharedErasedLease
    var admitted: _Admission[_Child[Self.Op], Self.E, NoneType]
    var context: RunContext
    var scope_identity: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.Op.E == FailureReason[Self.E]
        ), "owned child error must match domain"
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.E]()

    def _unsafe_commit[
        Start: def(mut RunContext) raises FailureReason[Self.E] -> Self.Op
    ](
        deinit self,
        mut scope: ScopeOwner[Self.E],
        start: Start,
    ) raises FailureReason[Self.E] -> OwnedFiber[Self.Op, Self.E]:
        if self.admitted.promise:
            if not scope._metadata:
                raise FailureReason[Self.E].refused(
                    Refusal(0, 0, 0, MemoryError.InvalidLayout)
                )
            ref expected = self.admitted.promise.value().metadata
            ref actual = scope._metadata.value()
            if (
                expected._unsafe_header != actual._unsafe_header
                or expected._unsafe_index != actual._unsafe_index
            ):
                raise FailureReason[Self.E].refused(
                    Refusal(0, 0, 0, MemoryError.InvalidLayout)
                )
        elif self.scope_identity != Int(Pointer(to=scope)):
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.InvalidLayout)
            )
        if scope.is_closed():
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.Closed)
            )
        if self.context.interrupted():
            raise FailureReason[Self.E].interrupted()
        var operation = start(self.context)
        var child = _Child[Self.Op](operation^, self.context^, False)
        child.completion = _ChildCompletion[Self.Op](
            unsafe_owner=self.completion^,
            unsafe_publish=_publish_owned_child[Self.Op, Self.E],
            unsafe_consume=_consume_owned_child[Self.Op, Self.E],
        )
        var fiber = ScopedFiber(
            scope._register[child=True](
                self.admitted^,
                child^,
                None,
                _poll_child[Self.E, Self.Op],
                _lose_child[Self.E, Self.Op],
                _interrupt_child[Self.Op],
            )
        )
        if scope._rejected_report:
            var context = RunContext()
            var settled, reason = scope._poll_registration_rejections(
                context, False
            )
            _ = settled
            if reason:
                raise reason.take()
        return fiber^._unsafe_into_owned[Self.E](self.observer^)


struct _ThinStandalone[E: Movable & Deinitable](
    UnsafeAuditedCapture, def(PrimaryOutcome[E]) raises FailureReason[E] -> None
):
    var body: def(PrimaryOutcome[Self.E]) thin raises FailureReason[
        Self.E
    ] -> None

    def __init__(
        out self,
        body: def(PrimaryOutcome[Self.E]) thin raises FailureReason[
            Self.E
        ] -> None,
    ):
        self.body = body

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __call__(
        self, primary: PrimaryOutcome[Self.E]
    ) raises FailureReason[Self.E]:
        self.body(primary)


trait HasScope(Movable):
    """Environment capability selecting this run's domain-typed resource scope.
    """

    comptime E: Movable & Deinitable

    def scope(ref self) -> ref[self] ScopeOwner[Self.E]:
        ...


struct _ThinRelease[T: Movable & Deinitable, E: Movable & Deinitable](
    UnsafeAuditedCapture, def(var T) raises E -> None
):
    var body: def(var Self.T) thin raises Self.E -> None

    def __init__(out self, body: def(var Self.T) thin raises Self.E -> None):
        self.body = body

    @staticmethod
    @inline(.always)
    def audit_capture():
        # A concrete thin role stores code only, never a captured environment.
        pass

    def __call__(self, var value: Self.T) raises Self.E:
        self.body(value^)


struct _ThinReasonRelease[T: Movable & Deinitable, E: Movable & Deinitable](
    UnsafeAuditedCapture, def(var T) raises FailureReason[E] -> None
):
    var body: def(var Self.T) thin raises FailureReason[Self.E] -> None

    def __init__(
        out self,
        body: def(var Self.T) thin raises FailureReason[Self.E] -> None,
    ):
        self.body = body

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __call__(self, var value: Self.T) raises FailureReason[Self.E]:
        self.body(value^)


struct _ThinOutcomeRelease[T: Movable & Deinitable, E: Movable & Deinitable](
    UnsafeAuditedCapture,
    def(var T, PrimaryOutcome[E]) raises FailureReason[E] -> None,
):
    var body: def(var Self.T, PrimaryOutcome[Self.E]) thin raises FailureReason[
        Self.E
    ] -> None

    def __init__(
        out self,
        body: def(var Self.T, PrimaryOutcome[Self.E]) thin raises FailureReason[
            Self.E
        ] -> None,
    ):
        self.body = body

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __call__(
        self, var value: Self.T, primary: PrimaryOutcome[Self.E]
    ) raises FailureReason[Self.E]:
        self.body(value^, primary)


struct ScopeOwner[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Unique cleanup authority with physically preadmitted resource ownership.

    Each acquisition admits resource, release, registration and error custody
    before entering business work. Close drains in LIFO order; abandonment
    invalidates values without claiming asynchronous release succeeded.
    """

    var _unsafe_head: Optional[ErasedLease]
    var _unsafe_children: Optional[ErasedLease]
    var _selected_memory: Optional[PreparedMemory]
    var _closed: Bool
    var _suspending_releases: Bool
    var _metadata: Optional[SharedSlot[_ScopeMetadata[Self.E]]]
    var _unsafe_rejected: Optional[ErasedLease]
    var _rejected_report: Optional[ScopeFinalization[Self.E]]
    var _metadata_owner: Bool
    var _metadata_close_started: Bool
    var _metadata_primary_transferred: Bool
    var _close_status: Int
    var _resource_application_memory: Optional[PreparedMemory]
    var _cleanup_context: Optional[RunContext]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, *, suspending_releases: Bool = False):
        self._unsafe_head = None
        self._unsafe_children = None
        self._selected_memory = None
        self._closed = False
        self._suspending_releases = suspending_releases
        self._metadata = None
        self._unsafe_rejected = None
        self._rejected_report = None
        self._metadata_owner = False
        self._metadata_close_started = False
        self._metadata_primary_transferred = False
        self._close_status = 1
        self._resource_application_memory = None
        self._cleanup_context = None

    def __deinit__(deinit self):
        if self._metadata_owner and self._metadata:
            _abandon_metadata_open(self._metadata.value())
        if not self._closed:
            Self._interrupt_children(self._unsafe_children)
        while self._unsafe_children:
            var entry = self._unsafe_children.take()
            var pointer = entry._unsafe_data().unsafe_bitcast[
                _Registration[Self.E]
            ]()
            if pointer[].previous:
                self._unsafe_children = pointer[].previous.take()
            _ = entry^
        while self._unsafe_head:
            var entry = self._unsafe_head.take()
            var pointer = entry._unsafe_data().unsafe_bitcast[
                _Registration[Self.E]
            ]()
            if pointer[].previous:
                self._unsafe_head = pointer[].previous.take()
            _ = entry^

        while self._unsafe_rejected:
            var entry = self._unsafe_rejected.take()
            var pointer = entry._unsafe_data().unsafe_bitcast[
                _Registration[Self.E]
            ]()
            if pointer[].previous:
                self._unsafe_rejected = pointer[].previous.take()
            _ = entry^

    @staticmethod
    def _unsafe_metadata_facade(
        metadata: SharedSlot[_ScopeMetadata[Self.E]],
    ) raises MemoryError -> Self:
        var result = Self(suspending_releases=True)
        result._metadata = metadata.try_clone()
        return result^

    def _promote_metadata(
        mut self,
        memory: PreparedMemory,
        var storage: Optional[PreparedMemory] = None,
        capacity: Int = Int.max,
    ) raises MemoryError:
        """Promote unique heads once; all facades then share this authority."""
        if self._metadata:
            if not self._matches_memory(memory):
                raise MemoryError(MemoryError.InvalidLayout)
            return
        if capacity < 0:
            raise MemoryError(MemoryError.InvalidRange)
        if not self._matches_memory(memory):
            raise MemoryError(MemoryError.InvalidLayout)
        var selected = storage.take() if storage else memory.try_clone()
        var reserved = selected.reserve[_ScopeMetadata[Self.E]]()
        var state = _ScopeMetadata[Self.E](
            memory.try_clone(), capacity, selected.try_clone()
        )
        if self._cleanup_context:
            state.cleanup_context = (
                self._cleanup_context.value()._cleanup_context()
            )
        state.head = self._unsafe_head^
        self._unsafe_head = None
        state.children = self._unsafe_children^
        self._unsafe_children = None
        state.phase = 2 if self._closed else 0
        state.close_started = self._closed
        state.status = self._close_status
        if state.head:
            var pointer = (
                state.head.value()
                ._unsafe_data()
                .unsafe_bitcast[_Registration[Self.E]]()
            )
            while True:
                state.registered += 1
                if not pointer[].previous:
                    break
                pointer = (
                    pointer[]
                    .previous.value()
                    ._unsafe_data()
                    .unsafe_bitcast[_Registration[Self.E]]()
                )
        if state.children:
            var pointer = (
                state.children.value()
                ._unsafe_data()
                .unsafe_bitcast[_Registration[Self.E]]()
            )
            while True:
                state.registered += 1
                if not pointer[].previous:
                    break
                pointer = (
                    pointer[]
                    .previous.value()
                    ._unsafe_data()
                    .unsafe_bitcast[_Registration[Self.E]]()
                )
        self._metadata = reserved^.initialize(state^).share()
        self._metadata_owner = True

    def _poll_metadata_owner_close(
        mut self,
        mut report: ScopeFinalization[Self.E],
        mut context: RunContext,
        allow_suspend: Bool,
    ) -> Bool:
        if not self._metadata_close_started:
            var gate = _ScopeMetadataGate(Pointer(to=self._metadata.value()))
            if gate.state[].phase == 0:
                gate.state[].phase = 1
                gate.state[].report = report^
                report = ScopeFinalization[Self.E](
                    PrimaryOutcome[Self.E].succeeded()
                )
                self._metadata_primary_transferred = True
            self._metadata_close_started = True
        if not _poll_metadata_close(
            self._metadata.value(), context, allow_suspend
        ):
            return False
        if not self._metadata_owner:
            report.primary = PrimaryOutcome[Self.E].defected(
                Defect.library(LibraryDefect.ScopeOutcomeConsumed)
            )
            return True
        var gate = _ScopeMetadataGate(Pointer(to=self._metadata.value()))
        if gate.state[].report:
            var canonical = gate.state[].report.take()
            _ = gate^
            if self._metadata_primary_transferred:
                report = canonical^
            else:
                var ignored, cleanups = canonical^._take_parts()
                _ = ignored^
                report.cleanups.append_custody(cleanups^)
                report.count = report.cleanups.count()
        return True

    def _select_cleanup_context(
        mut self, context: RunContext
    ) raises MemoryError:
        var captured = context._cleanup_context()
        self._cleanup_context = captured^

    def is_closed(self) -> Bool:
        if self._metadata:
            var gate = _ScopeMetadataGate(Pointer(to=self._metadata.value()))
            return gate.state[].phase != 0
        return self._closed

    def _matches_memory(self, memory: PreparedMemory) -> Bool:
        if self._metadata:
            return (
                self._metadata.value().value().memory._shares_allocation(memory)
            )
        if case .some(ref selected) = self._selected_memory:
            return selected._shares_allocation(memory)
        # Standalone scopes inherit the root of their first committed record.
        if case .some(ref entry) = self._unsafe_head:
            return memory._shares_header_allocation(entry._unsafe_header)
        if case .some(ref entry) = self._unsafe_children:
            return memory._shares_header_allocation(entry._unsafe_header)
        return True

    def _select_memory(mut self, memory: PreparedMemory) raises MemoryError:
        if not self._matches_memory(memory):
            raise MemoryError(MemoryError.InvalidLayout)
        if not self._selected_memory and not self._metadata:
            self._selected_memory = memory.try_clone()

    def _register[
        T: Movable & Deinitable, F: Movable & Deinitable, *, child: Bool = False
    ](
        mut self,
        var admitted: _Admission[T, Self.E, F],
        var value: T,
        var release: F,
        poll: def(
            _FinalizerPointer, PrimaryOutcome[Self.E], mut RunContext
        ) thin -> Optional[Outcome[NoneType, FailureReason[Self.E]]],
        lose: Optional[
            def(_FinalizerPointer) thin -> Optional[FailureReason[Self.E]]
        ] = None,
        interrupt: Optional[def(_FinalizerPointer, Int) thin -> None] = None,
    ) -> ResourceView[T, origin_of(self)]:
        var finalizer_slot = admitted.finalizer.take()
        var registration = admitted.registration.take()
        var cleanup = admitted.cleanup.take()
        var cell = admitted.cell.take()
        var view = admitted.view.take()
        cell._unsafe_mut_pointer()[].value = value^
        var previous: Optional[ErasedLease] = None
        if not admitted.promise:
            comptime if child:
                previous = self._unsafe_children^
                self._unsafe_children = None
            else:
                previous = self._unsafe_head^
                self._unsafe_head = None
        var cleanup_context: Optional[RunContext] = None
        if admitted.cleanup_context:
            cleanup_context = admitted.cleanup_context.take()
        var finalizer = finalizer_slot^.initialize(
            _Finalizer[T, F](cell^, release^, cleanup_context^)
        )
        var entry = (
            registration
            ^.initialize(
                _Registration[Self.E](
                    finalizer^.erase(),
                    poll,
                    lose,
                    interrupt,
                    previous^,
                    cleanup^,
                    tag_header=Int(view._unsafe_header) if child else 0,
                    tag_index=view._unsafe_index if child else -1,
                )
            ).erase()
        )
        if admitted.promise:
            var promise = admitted.promise.take()
            var rejected = promise._unsafe_commit[child=child](
                unsafe_entry=entry^
            )
            if rejected:
                var retired = rejected.take()
                var pointer = retired._unsafe_data().unsafe_bitcast[
                    _Registration[Self.E]
                ]()
                pointer[].previous = self._unsafe_rejected^
                self._unsafe_rejected = retired^
                if not self._rejected_report:
                    self._rejected_report = ScopeFinalization[Self.E](
                        PrimaryOutcome[Self.E].defected(
                            Defect.library(
                                LibraryDefect.ScopeRegistrationClosed
                            )
                        )
                    )
                comptime if not child:
                    var cell_pointer = view._unsafe_mut_pointer()
                    var cell_gate = _CellGuard(cell_pointer, Pointer(to=view))
                    cell_pointer[].retiring = True
                    _ = cell_gate^
        else:
            comptime if child:
                self._unsafe_children = entry^
            else:
                self._unsafe_head = entry^
        return ResourceView[T, origin_of(self)](
            view^,
            Pointer(to=self).unsafe_bitcast[UInt8](),
            admitted.view_memory.take(),
        )

    def _accept_standalone(mut self, var entry: ErasedLease):
        if self._metadata:
            var gate = _ScopeMetadataGate(Pointer(to=self._metadata.value()))
            var pointer = entry._unsafe_data().unsafe_bitcast[
                _Registration[Self.E]
            ]()
            if (
                gate.state[].phase == 0
                and gate.state[].registered + gate.state[].reserved
                < gate.state[].capacity
            ):
                if gate.state[].head:
                    pointer[].previous = gate.state[].head.take()
                gate.state[].head = entry^
                gate.state[].registered += 1
                return
            var primary = PrimaryOutcome[Self.E].defected(
                Defect.library(LibraryDefect.ScopeRegistrationClosed)
            )
            if gate.state[].phase == 0:
                primary = PrimaryOutcome[Self.E].refused(
                    Refusal(1, 0, 0, MemoryError.NoSlot)
                )
            _ = gate^
            pointer[].previous = self._unsafe_rejected^
            self._unsafe_rejected = entry^
            if not self._rejected_report:
                self._rejected_report = ScopeFinalization[Self.E](primary^)
            return
        var pointer = entry._unsafe_data().unsafe_bitcast[
            _Registration[Self.E]
        ]()
        pointer[].previous = self._unsafe_head^
        self._unsafe_head = entry^

    def _poll_registration_rejections(
        mut self, mut context: RunContext, allow_suspend: Bool = True
    ) -> Tuple[Bool, Optional[FailureReason[Self.E]]]:
        if not self._rejected_report:
            return True, None
        var self_wake = Int(
            context._wake.value()._owner._unsafe_mut_pointer()
        ) if context._wake else 0
        Self._interrupt_children(self._unsafe_rejected, self_wake)
        if not Self._drain(
            self._unsafe_rejected,
            self._rejected_report.value(),
            context,
            allow_suspend,
        ):
            return False, None
        var report = self._rejected_report.take()
        return True, report^.into_reason()

    def add_finalizer(
        mut self,
        memory: PreparedMemory,
        release: def(PrimaryOutcome[Self.E]) thin raises FailureReason[
            Self.E
        ] -> None,
    ) raises FailureReason[Self.E]:
        self.add_finalizer(memory, _ThinStandalone[Self.E](release))

    def add_finalizer[
        F: def(PrimaryOutcome[Self.E]) raises FailureReason[Self.E] -> None
    ](
        mut self,
        memory: PreparedMemory,
        var release: F,
    ) raises FailureReason[
        Self.E
    ]:
        """Admit a standalone cleanup without acquiring a placeholder resource.
        """
        var admitted: _StandaloneAdmission[_StandaloneSync[F], Self.E]
        try:
            admitted = _prepare_standalone[_StandaloneSync[F], Self.E](
                self, memory
            )
        except error:
            raise FailureReason[Self.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var entry = admitted.install(
            _StandaloneSync(release^), _poll_standalone_sync[Self.E, F]
        )
        if not self._closed:
            self._accept_standalone(entry^)
            return
        # A closed/closing scope does not adopt this entry or disturb earlier
        # pending cleanup. Settle this admitted synchronous release immediately.
        var report = ScopeFinalization[Self.E](
            PrimaryOutcome[Self.E].defected(
                Defect.library(LibraryDefect.ScopeRegistrationClosed)
            )
        )
        var pointer = entry._unsafe_data().unsafe_bitcast[
            _Registration[Self.E]
        ]()
        var context = RunContext()
        context.mask_depth = 1
        var settled = pointer[].poll(
            pointer[].storage._unsafe_data(), report.primary, context
        )
        try:
            _ = settled.take().take()
        except reason:
            retain_cleanup_failure(
                report.cleanups, reason^, pointer[].cleanup.take()
            )
        _ = entry^
        var reason = report^.into_reason()
        if reason:
            raise reason.take()

    def add_release[
        C: Movable & Deinitable,
        Op: PendingOperation,
        make: def(C, PrimaryOutcome[Self.E]) thin -> Op,
    ](
        mut self,
        memory: PreparedMemory,
        var capture: C,
    ) raises FailureReason[
        Self.E
    ]:
        """Register a cold standalone release; yielding close drives settlement.
        """
        comptime assert Op.A == NoneType, "standalone release must return None"
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "standalone release error must match E"
        if self._closed:
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.Closed)
            )
        if not self._suspending_releases:
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.InvalidLayout)
            )
        var admitted: _StandaloneAdmission[_StandaloneRelease[C, Op], Self.E]
        try:
            admitted = _prepare_standalone[_StandaloneRelease[C, Op], Self.E](
                self, memory
            )
        except error:
            raise FailureReason[Self.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        self._accept_standalone(
            admitted.install(
                _StandaloneRelease[C, Op](capture^, None),
                _poll_standalone_release[Self.E, C, Op, make],
                _lose_standalone_release[Self.E, C, Op],
            )
        )

    def acquire[
        T: Movable & Deinitable,
        Acquire: def() raises Self.E -> T,
        Refuse: def(MemoryError) -> Self.E,
    ](
        mut self,
        memory: PreparedMemory,
        acquire: Acquire,
        release: def(var T) thin raises Self.E -> None,
        refuse: Refuse,
    ) raises Self.E -> ResourceView[T, origin_of(self)]:
        """Normalize the concrete thin role into a reviewed code-only owner."""
        return self.acquire(
            memory, acquire, _ThinRelease[T, Self.E](release), refuse
        )

    def acquire_reason[
        T: Movable & Deinitable,
        Acquire: def() raises FailureReason[Self.E] -> T,
    ](
        mut self,
        memory: PreparedMemory,
        acquire: Acquire,
        release: def(var T) thin raises FailureReason[Self.E] -> None,
    ) raises FailureReason[Self.E] -> ResourceView[T, origin_of(self)]:
        return self.acquire_reason(
            memory, acquire, _ThinReasonRelease[T, Self.E](release)
        )

    def acquire_memory[
        T: Movable & Deinitable, Acquire: def() raises MemoryError -> T
    ](
        mut self,
        memory: PreparedMemory,
        acquire: Acquire,
        release: def(var T) thin raises FailureReason[Self.E] -> None,
    ) raises MemoryError -> ResourceView[T, origin_of(self)]:
        return self.acquire_memory(
            memory, acquire, _ThinReasonRelease[T, Self.E](release)
        )

    def acquire_outcome[
        T: Movable & Deinitable,
        Acquire: def() raises FailureReason[Self.E] -> T,
    ](
        mut self,
        memory: PreparedMemory,
        acquire: Acquire,
        release: def(var T, PrimaryOutcome[Self.E]) thin raises FailureReason[
            Self.E
        ] -> None,
    ) raises FailureReason[Self.E] -> ResourceView[T, origin_of(self)]:
        return self.acquire_outcome(
            memory, acquire, _ThinOutcomeRelease[T, Self.E](release)
        )

    def acquire[
        T: Movable & Deinitable,
        Acquire: def() raises Self.E -> T,
        Release: def(var T) raises Self.E -> None,
        Refuse: def(MemoryError) -> Self.E,
    ](
        mut self,
        memory: PreparedMemory,
        acquire: Acquire,
        var release: Release,
        refuse: Refuse,
    ) raises Self.E -> ResourceView[T, origin_of(self)]:
        """Direct domain-error acquisition; all storage is admitted first."""
        if self._closed:
            raise refuse(MemoryError(MemoryError.Closed))
        var admitted: _Admission[T, Self.E, Release]
        try:
            admitted = _prepare_resource[T, Self.E, Release](self, memory)
        except error:
            raise refuse(error)
        var value = acquire()
        return self._register(
            admitted^,
            value^,
            release^,
            _invoke_finalizer[
                T, Self.E, Release, _domain_release[T, Self.E, Release]
            ],
        )

    def acquire_reason[
        T: Movable & Deinitable,
        Acquire: def() raises FailureReason[Self.E] -> T,
        Release: def(var T) raises FailureReason[Self.E] -> None,
    ](
        mut self, memory: PreparedMemory, acquire: Acquire, var release: Release
    ) raises FailureReason[Self.E] -> ResourceView[T, origin_of(self)]:
        """Acquire without classifying refusal or any other runtime reason."""
        if self._closed:
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.Closed)
            )
        var admitted: _Admission[T, Self.E, Release]
        try:
            admitted = _prepare_resource[T, Self.E, Release](self, memory)
        except error:
            raise FailureReason[Self.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var value = acquire()
        return self._register(
            admitted^,
            value^,
            release^,
            _invoke_finalizer[
                T, Self.E, Release, _reason_release[T, Self.E, Release]
            ],
        )

    def acquire_memory[
        T: Movable & Deinitable,
        Acquire: def() raises MemoryError -> T,
        Release: def(var T) raises FailureReason[Self.E] -> None,
    ](
        mut self, memory: PreparedMemory, acquire: Acquire, var release: Release
    ) raises MemoryError -> ResourceView[T, origin_of(self)]:
        """Admission and acquisition with an exact allocation-refusal channel.
        """
        if self._closed:
            raise MemoryError(MemoryError.Closed)
        var admitted = _prepare_resource[T, Self.E, Release](self, memory)
        var value = acquire()
        return self._register(
            admitted^,
            value^,
            release^,
            _invoke_finalizer[
                T, Self.E, Release, _reason_release[T, Self.E, Release]
            ],
        )

    def acquire_outcome[
        T: Movable & Deinitable,
        Acquire: def() raises FailureReason[Self.E] -> T,
        Release: def(var T, PrimaryOutcome[Self.E]) raises FailureReason[
            Self.E
        ] -> None,
    ](
        mut self, memory: PreparedMemory, acquire: Acquire, var release: Release
    ) raises FailureReason[Self.E] -> ResourceView[T, origin_of(self)]:
        """Register an owned release that borrows the original primary outcome.
        """
        if self._closed:
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.Closed)
            )
        var admitted: _Admission[T, Self.E, Release]
        try:
            admitted = _prepare_resource[T, Self.E, Release](self, memory)
        except error:
            raise FailureReason[Self.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var value = acquire()
        return self._register(
            admitted^,
            value^,
            release^,
            _invoke_finalizer[
                T, Self.E, Release, _outcome_release[T, Self.E, Release]
            ],
        )

    def acquire_pending[
        T: Movable & Deinitable,
        Acquire: def() raises FailureReason[Self.E] -> T,
        Op: PendingOperation,
        release: def(var T, PrimaryOutcome[Self.E]) thin -> Op,
    ](
        mut self,
        memory: PreparedMemory,
        acquire: Acquire,
    ) raises FailureReason[
        Self.E
    ] -> ResourceView[T, origin_of(self)]:
        """Admit a release that can suspend in a scope driven by poll_close."""
        comptime assert Op.A == NoneType, "scope release must return None"
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "scope release error must match E"
        if self.is_closed():
            raise FailureReason[Self.E].defected(
                Defect.library(LibraryDefect.ScopeRegistrationClosed)
            )
        if not self._suspending_releases:
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.InvalidLayout)
            )
        var admitted: _Admission[T, Self.E, Optional[Op]]
        try:
            admitted = _prepare_resource[T, Self.E, Optional[Op]](self, memory)
        except error:
            raise FailureReason[Self.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var value = acquire()
        return self._register(
            admitted^,
            value^,
            Optional[Op](),
            _poll_finalizer[T, Self.E, Op, release],
            _lose_finalizer[T, Self.E, Op],
        )

    def fork_owned[
        Op: PendingOperation, Start: def() raises FailureReason[Self.E] -> Op
    ](
        mut self,
        memory: PreparedMemory,
        mut context: RunContext,
        start: Start,
    ) raises FailureReason[Self.E] -> OwnedFiber[Op, Self.E]:
        def start_child(
            mut child: RunContext,
        ) raises FailureReason[Self.E] {start} -> Op:
            return start()

        return self._fork_owned_with_context(memory, context, start_child)

    def _retire_owned_child[
        Op: PendingOperation
    ](mut self, fiber: OwnedFiber[Op, Self.E]) -> Bool:
        """Retire only terminal observed work, before close claims the list."""
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "child error must match scope"
        var cell = fiber._unsafe_cell._unsafe_mut_pointer()
        var cell_gate = _CellGuard(cell, Pointer(to=fiber._unsafe_cell))
        var terminal = (
            cell[].active == 0
            and Bool(cell[].value)
            and cell[].value.value().observed
        )
        _ = cell_gate^
        if not terminal:
            return False
        var completion = fiber._unsafe_completion._unsafe_data().unsafe_bitcast[
            _OwnedCompletion[Op.A, Self.E]
        ]()
        if completion[].observed.load() == 0:
            return False
        var retired: Optional[ErasedLease]
        if self._metadata:
            var gate = _ScopeMetadataGate(Pointer(to=self._metadata.value()))
            if gate.state[].phase != 0:
                return False
            retired = _remove_child_registration[Self.E](
                gate.state[].children,
                Int(fiber._unsafe_cell._unsafe_header),
                fiber._unsafe_cell._unsafe_index,
            )
            if retired:
                gate.state[].registered -= 1
            _ = gate^
        else:
            if self._closed:
                return False
            retired = _remove_child_registration[Self.E](
                self._unsafe_children,
                Int(fiber._unsafe_cell._unsafe_header),
                fiber._unsafe_cell._unsafe_index,
            )
        var removed = Bool(retired)
        # The detached registration no longer links into the list. Its Op,
        # environment, cancellation context and callbacks retire outside gates.
        _ = retired^
        return removed

    def _unsafe_prepare_owned_child[
        Op: PendingOperation
    ](
        mut self,
        memory: PreparedMemory,
        mut context: RunContext,
    ) raises FailureReason[Self.E] -> _PreparedOwnedChild[Op, Self.E]:
        try:
            return self._prepare_owned_child_checked[Op](memory, context)
        except error:
            raise error^.into_reason()

    def _prepare_owned_child_checked[
        Op: PendingOperation
    ](
        mut self,
        memory: PreparedMemory,
        mut context: RunContext,
    ) raises TaskAdmissionError[Self.E] -> _PreparedOwnedChild[Op, Self.E]:
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "owned child error must match scope E"
        if self.is_closed():
            raise TaskAdmissionError[Self.E].memory(
                MemoryError(MemoryError.Closed)
            )
        if context.interrupted():
            raise TaskAdmissionError[Self.E].native(
                FailureReason[Self.E].interrupted()
            )
        if not self._suspending_releases or not self._matches_memory(memory):
            raise TaskAdmissionError[Self.E].memory(
                MemoryError(MemoryError.InvalidLayout)
            )
        require_owned_capture[Op]()
        try:
            self._select_cleanup_context(context)
            var deferred = Deferred[Op.A, Self.E].prepare(memory)
            var record = memory.reserve[_OwnedCompletion[Op.A, Self.E]]()
            var completion = (
                record
                ^.initialize(
                    _OwnedCompletion[Op.A, Self.E](deferred^, Atomic[Int64](0))
                )
                .erase()
                .share()
            )
            var observer = completion.try_clone()
            var admitted = _prepare_resource[_Child[Op], Self.E, NoneType](
                self, memory
            )
            var child_context = context._fork(memory)
            return _PreparedOwnedChild[Op, Self.E](
                completion^,
                observer^,
                admitted^,
                child_context^,
                Int(Pointer(to=self)),
            )
        except error:
            raise TaskAdmissionError[Self.E].memory(error^)

    def _fork_owned_with_context[
        Op: PendingOperation,
        Start: def(mut RunContext) raises FailureReason[Self.E] -> Op,
    ](
        mut self,
        memory: PreparedMemory,
        mut context: RunContext,
        start: Start,
    ) raises FailureReason[Self.E] -> OwnedFiber[Op, Self.E]:
        var had_parent_link = Bool(context._published)
        try:
            var prepared = self._unsafe_prepare_owned_child[Op](memory, context)
            return prepared^._unsafe_commit(self, start)
        except reason:
            if not had_parent_link:
                context._published = None
            raise reason^

    def fork[
        Op: PendingOperation,
        Start: def() raises FailureReason[Self.E] -> Op,
    ](
        mut self,
        memory: PreparedMemory,
        mut context: RunContext,
        start: Start,
    ) raises FailureReason[Self.E] -> ScopedFiber[Op, origin_of(self)]:
        """Admit child custody before starting work and keep it until settlement.
        """

        def start_child(
            mut child: RunContext,
        ) raises FailureReason[Self.E] {start} -> Op:
            return start()

        return self._fork_with_context(memory, context, start_child)

    def _fork_with_context[
        Op: PendingOperation,
        Start: def(mut RunContext) raises FailureReason[Self.E] -> Op,
    ](
        mut self,
        memory: PreparedMemory,
        mut context: RunContext,
        start: Start,
    ) raises FailureReason[Self.E] -> ScopedFiber[Op, origin_of(self)]:
        comptime assert (
            Op.E == FailureReason[Self.E]
        ), "scope child error must match E"
        if self._closed:
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.Closed)
            )
        if context.interrupted():
            raise FailureReason[Self.E].interrupted()
        if not self._suspending_releases:
            raise FailureReason[Self.E].refused(
                Refusal(0, 0, 0, MemoryError.InvalidLayout)
            )
        var admitted: _Admission[_Child[Op], Self.E, NoneType]
        var child_context: RunContext
        var had_parent_link = Bool(context._published)
        try:
            self._select_cleanup_context(context)
            admitted = _prepare_resource[_Child[Op], Self.E, NoneType](
                self, memory
            )
            child_context = context._fork(memory)
        except error:
            raise FailureReason[Self.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        var operation: Op
        try:
            operation = start(child_context)
        except error:
            if not had_parent_link:
                context._published = None
            raise error^
        return ScopedFiber(
            self._register[child=True](
                admitted^,
                _Child(operation^, child_context^, False),
                None,
                _poll_child[Self.E, Op],
                _lose_child[Self.E, Op],
                _interrupt_child[Op],
            )
        )

    def close_collect(
        mut self, var primary: PrimaryOutcome[Self.E]
    ) -> ScopeFinalization[Self.E]:
        """Close synchronously, reporting any pending release through loss handling.
        """
        var report = ScopeFinalization[Self.E](primary^)
        var context = RunContext()
        _ = self._poll_close(report, context, allow_suspend=False)
        return report^

    def poll_close(
        mut self, mut report: ScopeFinalization[Self.E], mut context: RunContext
    ) -> Bool:
        """Drive LIFO close and preserve the report after settlement."""
        if self._metadata:
            return self._poll_metadata_owner_close(report, context, True)
        if self._closed and not self._unsafe_children and not self._unsafe_head:
            return True
        if not self._poll_close(report, context, allow_suspend=True):
            return False
        if context.interrupted() and report.primary.is_success():
            report.primary = PrimaryOutcome[Self.E].interrupted()
        return True

    def _poll_close(
        mut self,
        mut report: ScopeFinalization[Self.E],
        mut context: RunContext,
        allow_suspend: Bool,
    ) -> Bool:
        if self._metadata:
            return self._poll_metadata_owner_close(
                report, context, allow_suspend
            )
        if not self._closed:
            self._closed = True
            var self_wake = Int(
                context._wake.value()._owner._unsafe_mut_pointer()
            ) if context._wake else 0
            Self._interrupt_children(self._unsafe_children, self_wake)
        if not Self._drain(
            self._unsafe_children, report, context, allow_suspend
        ):
            return False
        if not Self._drain(self._unsafe_head, report, context, allow_suspend):
            return False
        report.count = report.cleanups.count()
        self._close_status = 2 if report.has_failures() else 1
        return True

    @staticmethod
    def _interrupt_children(
        head: Optional[ErasedLease], suppress_wake_cell: Int = 0
    ):
        if not head:
            return
        # Every link is owned by the unchanged head throughout this traversal.
        var entry = (
            head.value()._unsafe_data().unsafe_bitcast[_Registration[Self.E]]()
        )
        while True:
            if entry[].interrupt:
                entry[].interrupt.value()(
                    entry[].storage._unsafe_data(), suppress_wake_cell
                )
            if not entry[].previous:
                return
            entry = (
                entry[]
                .previous.value()
                ._unsafe_data()
                .unsafe_bitcast[_Registration[Self.E]]()
            )

    @staticmethod
    def _drain(
        mut head: Optional[ErasedLease],
        mut report: ScopeFinalization[Self.E],
        mut context: RunContext,
        allow_suspend: Bool,
    ) -> Bool:
        while head:
            var pointer = (
                head.value()
                ._unsafe_data()
                .unsafe_bitcast[_Registration[Self.E]]()
            )
            var depth = context.mask_depth
            context.mask_depth = max(depth, 1)
            var settled = pointer[].poll(
                pointer[].storage._unsafe_data(), report.primary, context
            )
            if settled:
                try:
                    _ = settled.take().take()
                except reason:
                    retain_cleanup_failure(
                        report.cleanups, reason^, pointer[].cleanup.take()
                    )
            elif allow_suspend:
                context.mask_depth = depth
                return False
            elif pointer[].lose:
                # Start a previously unstarted protected release once before
                # delegating pending settlement to its acknowledged loss role.
                var lost = pointer[].lose.value()(
                    pointer[].storage._unsafe_data()
                )
                if lost:
                    retain_cleanup_failure(
                        report.cleanups, lost.take(), pointer[].cleanup.take()
                    )
            else:
                retain_cleanup_failure(
                    report.cleanups,
                    FailureReason[Self.E].defected(
                        Defect.library(LibraryDefect.ScopeCloseDriverDropped)
                    ),
                    pointer[].cleanup.take(),
                )
            context.mask_depth = depth
            var entry = head.take()
            if pointer[].previous:
                head = pointer[].previous.take()
            # The erased pointer is untracked. Keep its unique storage owner
            # visibly alive until every callback and custody transfer finishes.
            _ = entry^
        return True

    def close[
        Failure: def(var CleanupFailure[Self.E]) -> None
    ](mut self, failure: Failure):
        var report = self.close_collect(PrimaryOutcome[Self.E].succeeded())
        report.drain(failure)

    def close_exit(
        mut self, var primary: PrimaryOutcome[Self.E]
    ) -> Outcome[PrimaryOutcome[Self.E], FailureReason[Self.E]]:
        var report = self.close_collect(primary^)
        if report.cleanups.count() == 0:
            return Outcome[
                PrimaryOutcome[Self.E], FailureReason[Self.E]
            ].success(report.take_primary())
        var primary_outcome, cleanups = report^._take_parts()
        var ready = cleanups.pop_ready()
        var first = ready.take()
        var details = Finalization[Self.E](primary_outcome^, first^)
        details.cleanups.append_custody(cleanups^)
        return Outcome[PrimaryOutcome[Self.E], FailureReason[Self.E]].failure(
            FailureReason[Self.E].finalization_failed(details^)
        )


struct ScopeFinalization[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Original primary and every ordered cleanup failure in admitted records.
    """

    var primary: PrimaryOutcome[Self.E]
    var cleanups: CleanupCustody[Self.E]
    var count: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, var primary: PrimaryOutcome[Self.E]):
        self.primary = primary^
        self.cleanups = CleanupCustody[Self.E]()
        self.count = 0

    def _take_parts(
        deinit self,
    ) -> Tuple[PrimaryOutcome[Self.E], CleanupCustody[Self.E]]:
        return (self.primary^, self.cleanups^)

    def take_primary(mut self) -> PrimaryOutcome[Self.E]:
        var primary = self.primary^
        self.primary = PrimaryOutcome[Self.E].succeeded()
        return primary^

    def into_reason(deinit self) -> Optional[FailureReason[Self.E]]:
        if self.cleanups.count() == 0:
            return self.primary^.into_reason()
        var details = Finalization[Self.E](
            primary=self.primary^, transferred_cleanups=self.cleanups^
        )
        return FailureReason[Self.E].finalization_failed(details^)

    def has_failures(self) -> Bool:
        return self.cleanups.count() != 0

    def drain[F: def(var CleanupFailure[Self.E]) -> None](mut self, consume: F):
        while self.cleanups.count():
            var failure = self.cleanups.pop()
            if failure:
                consume(failure.take())
        self.count = 0


def retain_cleanup_failure[
    E: Movable & Deinitable
](
    mut custody: CleanupCustody[E],
    var reason: FailureReason[E],
    var reserved: Reservation[CleanupRecord[E]],
):
    """Append a complete cleanup reason using already-owned physical storage.

    The caller reserves this record before starting the protected operation.
    Nested finalization transfers its admitted chain in observation order.
    """
    try:
        var failure = reason^.into_cleanup()
        custody.append(ReadyCleanup[E](reserved^, failure^))
    except compound:
        var primary, additional = compound^._take_parts()
        var secondary = primary^.into_cleanup()
        if secondary:
            custody.append(ReadyCleanup[E](reserved^, secondary.take()))
        custody.append_custody(additional^)


def finish_cleanup[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    var body: Outcome[A, FailureReason[E]],
    var cleanup: Outcome[NoneType, FailureReason[E]],
    var reserved: Reservation[CleanupRecord[E]],
) -> Outcome[A, FailureReason[E]]:
    """Retain primary plus complete cleanup failures without boundary mapping.
    """
    var reason: FailureReason[E]
    try:
        _ = cleanup^.take()
        return body^
    except failure:
        reason = failure^
    var primary = PrimaryOutcome[E].succeeded()
    var custody = CleanupCustody[E]()
    try:
        _ = body^.take()
    except failure:
        try:
            primary = failure^.into_primary()
        except compound:
            var original, earlier = compound^._take_parts()
            primary = original^
            custody.append_custody(earlier^)
    retain_cleanup_failure(custody, reason^, reserved^)
    var details = Finalization[E](
        primary=primary^, transferred_cleanups=custody^
    )
    return Outcome[A, FailureReason[E]].failure(
        FailureReason[E].finalization_failed(details^)
    )


struct ScopedOperation[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Resource: Movable & Deinitable,
    Acquire: Movable & Deinitable,
    Use: Movable & Deinitable,
    Release: Movable & Deinitable,
    acquire_poll: def(mut Acquire, mut RunContext) thin -> Optional[
        Outcome[Resource, ErrorType]
    ],
    use_factory: def(Resource) thin -> Use,
    use_poll: def(mut Use, mut RunContext) thin -> Optional[
        Outcome[Value, ErrorType]
    ],
    release_factory: def(
        var Resource, Outcome[Value, ErrorType]
    ) thin -> Release,
    release_poll: def(mut Release, mut RunContext) thin -> Optional[
        Outcome[NoneType, ErrorType]
    ],
    cleanup_failure: def(
        var Outcome[Value, ErrorType], var ErrorType
    ) thin -> Outcome[Value, ErrorType],
    on_cancelled: def() thin -> ErrorType,
    on_driver_lost: def() thin -> ErrorType,
](PendingOperation, UnsafeAuditedCapture):
    """Admitted acquire/use/release polling with a protected ownership handoff.

    Pass this cold operation to owned_run(), which reserves its full typed
    record and completion before polling acquisition. A late acquisition moves
    into that record before cancellation can skip use. Cleanup always settles
    before the original body result or classified cleanup failure is published.
    """

    comptime A = Self.Value
    comptime E = Self.ErrorType
    var _acquire: Self.Acquire
    var _resource: Optional[Self.Resource]
    var _use: Optional[Self.Use]
    var _release: Optional[Self.Release]
    var _body: Optional[Outcome[Self.A, Self.E]]
    var _stage: Int
    var _interrupt_requested: Bool
    var _interrupt_forwarded: Bool
    var _acquire_started: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Static thin roles retain code only. Every runtime phase/payload is
        # checked independently; dependent borrowed phases are not exempted.
        require_owned_capture[Self.Acquire]()
        require_owned_capture[Self.Use]()
        require_owned_capture[Self.Release]()
        require_owned_capture[Self.Resource]()
        require_owned_capture[Self.Value]()
        require_owned_capture[Self.ErrorType]()

    def __init__(out self, var acquire: Self.Acquire):
        self._acquire = acquire^
        self._resource = None
        self._use = None
        self._release = None
        self._body = None
        self._stage = 0
        self._interrupt_requested = False
        self._interrupt_forwarded = False
        self._acquire_started = False

    def cancelled(self) -> Self.E:
        return Self.on_cancelled()

    def driver_lost(self) -> Self.E:
        return Self.on_driver_lost()

    def request_interrupt(mut self):
        if self._stage == 3:
            return
        self._interrupt_requested = True
        if self._interrupt_forwarded:
            return
        if self._stage == 0:
            comptime if conforms_to(Self.Acquire, PendingOperation):
                self._acquire.request_interrupt()
            self._interrupt_forwarded = True
        elif self._stage == 1:
            comptime if conforms_to(Self.Use, PendingOperation):
                self._use.value().request_interrupt()
            self._interrupt_forwarded = True

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self._stage == 3:
            return Outcome[Self.A, Self.E].failure(self.driver_lost())
        if self._stage == 0:
            # Cold loss must not start acquisition or create a resource.
            self._stage = 3
            if not self._acquire_started:
                return Outcome[Self.A, Self.E].failure(self.driver_lost())
            comptime if conforms_to(Self.Acquire, PendingOperation):
                comptime if Self.Acquire.A == Self.Resource and Self.Acquire.E == Self.E:
                    var acquired = self._acquire.settle_driver_loss_outcome()
                    try:
                        self._resource = rebind_var[Self.Resource](
                            acquired^.take()
                        )
                    except error:
                        return Outcome[Self.A, Self.E].failure(
                            rebind_var[Self.E](error^)
                        )
                else:
                    _ = self._acquire.settle_driver_loss_outcome()
                    return Outcome[Self.A, Self.E].failure(self.driver_lost())
            else:
                return Outcome[Self.A, Self.E].failure(self.driver_lost())
            # Late ownership requires release, without constructing use.
            self._body = Outcome[Self.A, Self.E].failure(self.driver_lost())
            self._stage = 2
        if self._stage == 1:
            self._stage = 2
            self._body = Outcome[Self.A, Self.E].failure(self.driver_lost())
            comptime if conforms_to(Self.Use, PendingOperation):
                comptime if Self.Use.A == Self.A and Self.Use.E == Self.E:
                    self._body = rebind_var[Outcome[Self.A, Self.E]](
                        self._use.value().settle_driver_loss_outcome()
                    )
                else:
                    _ = self._use.value().settle_driver_loss_outcome()
            self._use = None
        if not self._release:
            self._release = Self.release_factory(
                self._resource.take(), self._body.value()
            )
        self._stage = 3
        comptime if conforms_to(Self.Release, PendingOperation):
            comptime if Self.Release.A == NoneType and Self.Release.E == Self.E:
                var released = (
                    self._release.value().settle_driver_loss_outcome()
                )
                self._release = None
                try:
                    _ = released^.take()
                except error:
                    return Self.cleanup_failure(
                        self._body.take(), rebind_var[Self.E](error^)
                    )
                return self._body.take()
            else:
                _ = self._release.value().settle_driver_loss_outcome()
                self._release = None
        # Callback-only states expose no synchronous acknowledgment role.
        # Their ordinary destructors remain responsible; completion is unknown.
        return Outcome[Self.A, Self.E].failure(self.driver_lost())

    def settle_driver_loss(mut self) -> Self.E:
        var settled = self.settle_driver_loss_outcome()
        try:
            _ = settled^.take()
        except error:
            return error^
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._interrupt_requested:
            context.request_cancel()
        if context.interrupted():
            self.request_interrupt()
        if self._stage == 0:
            self._acquire_started = True
            var acquired = Self.acquire_poll(self._acquire, context)
            if not acquired:
                return None
            try:
                self._resource = acquired.take().take()
            except error:
                self._stage = 3
                return Outcome[Self.A, Self.E].failure(error^)
            # Ownership is installed before this checkpoint, even when the
            # acquiring operation requested cancellation in its final poll.
            if context.interrupted():
                self._body = Outcome[Self.A, Self.E].failure(self.cancelled())
                self._stage = 2
            else:
                self._use = Self.use_factory(self._resource.value())
                self._stage = 1
                self._interrupt_forwarded = False
        if self._stage == 1:
            var body = Self.use_poll(self._use.value(), context)
            if not body:
                return None
            self._body = body.take()
            self._use = None
            self._stage = 2
        if self._stage == 2:
            if not self._release:
                self._release = Self.release_factory(
                    self._resource.take(), self._body.value()
                )
            context.mask_depth += 1
            var released = Self.release_poll(self._release.value(), context)
            context.mask_depth -= 1
            if not released:
                return None
            self._release = None
            self._stage = 3
            # Release sees the original body outcome under the mask. Once it
            # settles, a newly visible interruption supersedes success and is
            # also the primary outcome when release itself failed.
            if context.interrupted() and self._body.value().is_success():
                self._body = Outcome[Self.A, Self.E].failure(self.cancelled())
            try:
                _ = released.take().take()
            except error:
                return Self.cleanup_failure(self._body.take(), error^)
            return self._body.take()
        return None
