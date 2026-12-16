"""Persistent opening with physically bounded wait admission."""

from ..memory.admission import BoundedFailureReason
from ..core.capture import UnsafeAuditedCapture
from ..core.computation import Effect, HasMemory, Exit
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    _checked_add,
)
from ..core.outcome import Defect, Outcome, Refusal
from ..core.defect import LibraryDefect
from ..runtime.poll import PendingOperation, RunContext
from .deferred import (
    Deferred,
    DeferredWait,
    WaitCancellation,
    _State as _DeferredState,
    _WaitRecord,
)
from std.sys import size_of


struct _FlagRegion:
    pass


struct _ListenerRegion:
    pass


struct PreparedLatch(Movable, UnsafeAuditedCapture):
    """Persistent opening with exclusive reset after all waiters retire."""

    var _state: Deferred[NoneType, NoneType]
    var _listeners: Optional[PreparedMemory]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The only retained state is an owned completion with no payload.
        pass

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self._state = Deferred[NoneType, NoneType].prepare(memory)
        self._listeners = None

    def __init__(
        out self,
        *,
        var unsafe_state: Deferred[NoneType, NoneType],
        var unsafe_listeners: Optional[PreparedMemory] = None,
    ):
        """Transfer a state owned by an existing latch."""
        self._state = unsafe_state^
        self._listeners = unsafe_listeners^

    @staticmethod
    def storage_bytes(
        capacity: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        """Physical nested-plan demand, including both regions and metadata."""
        var root = PreparedMemory.storage_bytes(0, 0, alignment)
        var flag = PreparedMemory.storage_bytes(
            1, size_of[_DeferredState[NoneType, NoneType]](), alignment
        )
        var listeners = PreparedMemory.storage_bytes(
            capacity, size_of[_WaitRecord](), alignment
        )
        return _checked_add(root, _checked_add(flag, listeners))

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        capacity: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        """Fund all flag/listener storage from one selected R allocation."""
        var plan = MemoryPlan(
            Self.storage_bytes(capacity, alignment),
            backing=memory,
            alignment=alignment,
        )
        var flags = plan.partition(
            Partition[_FlagRegion](
                1, size_of[_DeferredState[NoneType, NoneType]](), alignment
            )
        )
        var listeners = plan.partition(
            Partition[_ListenerRegion](
                capacity, size_of[_WaitRecord](), alignment
            )
        )
        var result = Self(flags.select(RegionKey[_FlagRegion]()))
        result._listeners = listeners.select(
            RegionKey[_ListenerRegion]()
        ).try_clone()
        _ = plan^.seal()
        return result^

    def try_clone(self) raises MemoryError -> Self:
        """Retain the existing latch cell under its physical owner limit."""
        var listeners: Optional[PreparedMemory] = None
        if case .some(ref selected) = self._listeners:
            listeners = selected.try_clone()
        return Self(
            unsafe_state=self._state.try_clone(), unsafe_listeners=listeners^
        )

    def reset(mut self) raises MemoryError:
        """Reset only when every other handle and waiter has retired."""
        self._state._reset_exclusive()

    def is_open(self) -> Bool:
        return self._state._is_published()

    def open(self) -> Bool:
        """Publish readiness and return True only for the first opener."""
        return not self._state.publish_now(
            Exit[NoneType, NoneType].success(None)
        )

    def open_now(self) -> Bool:
        return self.open()

    def wait(self) raises MemoryError -> PreparedLatchWait:
        """Reserve a listener from this latch's startup-provisioned inventory.
        """
        if not self._listeners:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        return self.wait[
            BoundedFailureReason[NoneType, 0],
            _interrupted[NoneType],
            _driver_lost[NoneType],
        ](self._listeners.value())

    def wait[
        Failure: Movable & Deinitable,
        on_cancel: def() thin -> Failure,
        on_driver_loss: def() thin -> Failure,
    ](self, listeners: PreparedMemory) raises MemoryError -> LatchWait[
        Failure, on_cancel, on_driver_loss
    ]:
        """Retain the flag and acquire the physical listener before a run."""
        return LatchWait[Failure, on_cancel, on_driver_loss](
            self._state.wait(listeners)
        )


struct LatchWait[
    Failure: Movable & Deinitable,
    on_cancel: def() thin -> Failure,
    on_driver_loss: def() thin -> Failure,
](PendingOperation, UnsafeAuditedCapture):
    """Admitted poll or native-await listener of persistent opening."""

    comptime A = NoneType
    comptime E = Self.Failure
    var _waiter: Optional[DeferredWait[NoneType, NoneType]]
    var _settled_state: Optional[Deferred[NoneType, NoneType]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The state and listener slots are both owned. Failure is produced by
        # thin callbacks, never retained in this operation.
        pass

    def __init__(out self, var waiter: DeferredWait[NoneType, NoneType]):
        self._waiter = waiter^
        self._settled_state = None

    def __init__(
        out self,
        *,
        var unsafe_waiter: Optional[DeferredWait[NoneType, NoneType]],
        var unsafe_state: Optional[Deferred[NoneType, NoneType]],
    ):
        # Transfer an existing listener without changing its physical custody.
        self._waiter = unsafe_waiter^
        self._settled_state = unsafe_state^

    def with_context[
        E: Movable & Deinitable
    ](deinit self) -> LatchWait[
        BoundedFailureReason[E, 0], _interrupted[E], _driver_lost[E]
    ]:
        """Select typed Effect interruption for this existing registration."""
        return LatchWait[
            BoundedFailureReason[E, 0], _interrupted[E], _driver_lost[E]
        ](unsafe_waiter=self._waiter^, unsafe_state=self._settled_state^)

    def poll(mut self) -> Optional[Outcome[NoneType, Self.E]]:
        """Observe the admitted raw wait without an Effect cancellation context.
        """
        var context = RunContext()
        return self.poll(context)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if not self._waiter:
            return None
        var ready = self._waiter.value().poll(context)
        if case .some(opened) = ready:
            return self._finish(opened)
        return None

    def _poll_effect(
        mut self,
        mut context: RunContext,
    ) raises MemoryError -> Optional[Outcome[NoneType, Self.E]]:
        if not self._waiter:
            return None
        var ready = self._waiter.value()._poll_effect(context)
        if case .some(opened) = ready:
            return self._finish(opened)
        return None

    def _finish(mut self, opened: Bool) -> Outcome[NoneType, Self.E]:
        self._settled_state = self._waiter.take()._retire_listener()
        if opened:
            return Outcome[NoneType, Self.E].success(None)
        return Outcome[NoneType, Self.E].failure(self.cancelled())

    def cancellation(
        self,
    ) raises MemoryError -> WaitCancellation[NoneType, NoneType]:
        """Retain a handle that cancels only this listener."""
        if not self._waiter:
            raise MemoryError(MemoryError.Closed)
        return self._waiter.value().cancellation()

    @inline(.always)
    def __await__(mut self) -> Optional[Outcome[NoneType, Self.E]]:
        """Wait for opening or local cancellation, transferring the outcome."""
        if not self._waiter:
            return None
        var opened = self._waiter.value().__await__()
        return self._finish(opened)

    def request_interrupt(mut self):
        if case .some(ref waiter) = self._waiter:
            waiter.cancel()

    def cancelled(self) -> Self.E:
        return Self.on_cancel()

    def driver_lost(self) -> Self.E:
        return Self.on_driver_loss()


trait HasLatch(HasMemory):
    """Select latch state and listener capacity from the running environment."""

    def latch(ref self) -> ref[self] PreparedLatch:
        ...

    def latch_listeners(ref self) -> ref[self] PreparedMemory:
        ...


def _interrupted[E: Movable & Deinitable]() -> BoundedFailureReason[E, 0]:
    return BoundedFailureReason[E, 0].interrupted()


def _driver_lost[E: Movable & Deinitable]() -> BoundedFailureReason[E, 0]:
    return BoundedFailureReason[E, 0].defected(
        Defect.library(LibraryDefect.RunDriverDropped)
    )


struct _AwaitLatch[Failure: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = BoundedFailureReason[Self.Failure, 0]
    comptime Wait = LatchWait[
        Self.E, _interrupted[Self.Failure], _driver_lost[Self.Failure]
    ]
    var _wait: Optional[Self.Wait]
    var _refusal: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Wait.audit_capture()
        # Refusal stores only the allocation error's numeric metadata.

    def __init__(out self, var waiter: Self.Wait):
        self._wait = waiter^
        self._refusal = None

    def __init__(out self, var refusal: MemoryError):
        self._wait = None
        self._refusal = refusal^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self._refusal:
            var error = self._refusal.take()
            return Outcome[Self.A, Self.E].failure(
                Self.E.refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        if case .some(ref waiter) = self._wait:
            try:
                return waiter._poll_effect(context)
            except error:
                self._wait = None
                return Outcome[NoneType, Self.E].failure(
                    Self.E.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
        return None

    def cancelled(self) -> Self.E:
        return _interrupted[Self.Failure]()

    def driver_lost(self) -> Self.E:
        return _driver_lost[Self.Failure]()

    def request_interrupt(mut self):
        if case .some(ref waiter) = self._wait:
            waiter.request_interrupt()


def _select_wait[
    R: HasLatch,
    E: Movable & Deinitable,
](unused: NoneType, mut environment: R) -> _AwaitLatch[E]:
    try:
        return _AwaitLatch[E](
            environment.latch().wait[
                BoundedFailureReason[E, 0], _interrupted[E], _driver_lost[E]
            ](environment.latch_listeners())
        )
    except error:
        return _AwaitLatch[E](error^)


def await_latch[
    R: HasLatch,
    E: Movable & Deinitable,
    on_memory: def(MemoryError) thin -> E,
](mut construction: PreparedMemory) -> Effect[NoneType, E, R]:
    """Build a cold wait using R's latch and listener pool when polled."""
    return Effect[NoneType, E, R].pending_bounded[
        NoneType,
        _AwaitLatch[E],
        0,
        _select_wait[R, E],
        on_memory,
    ](None, construction)


def _open[
    R: HasLatch, E: Movable & Deinitable
](unused: NoneType, mut environment: R) -> Outcome[Bool, E]:
    return Outcome[Bool, E].success(environment.latch().open())


def open_latch[
    R: HasLatch, E: Movable & Deinitable, on_memory: def(MemoryError) thin -> E
](mut construction: PreparedMemory) -> Effect[Bool, E, R]:
    """Describe opening the latch selected by R after output admission."""
    return Effect[Bool, E, R].leaf[NoneType, _open[R, E], on_memory](
        None, construction
    )


comptime PreparedLatchWait = LatchWait[
    BoundedFailureReason[NoneType, 0],
    _interrupted[NoneType],
    _driver_lost[NoneType],
]


struct Latch(Movable, UnsafeAuditedCapture):
    """Persistent signal with ordinary per-run R-funded listener admission."""

    var _flag: PreparedLatch

    @staticmethod
    @inline(.always)
    def audit_capture():
        PreparedLatch.audit_capture()

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self._flag = PreparedLatch(memory)

    def __init__(out self, *, var unsafe_flag: PreparedLatch):
        self._flag = unsafe_flag^

    @staticmethod
    def new(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(memory)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_flag=self._flag.try_clone())

    def is_open(self) -> Bool:
        return self._flag.is_open()

    @staticmethod
    def make[
        E: Movable & Deinitable,
        R: HasMemory,
        on_memory: def(MemoryError) thin -> E,
    ](mut construction: PreparedMemory) -> Effect[Self, E, R]:
        return Effect[Self, E, R].leaf_reason[
            NoneType, _make_latch[E, R], on_memory
        ](None, construction)

    def open[
        E: Movable & Deinitable,
        R: HasMemory,
        on_memory: def(MemoryError) thin -> E,
    ](self, mut construction: PreparedMemory) -> Effect[Bool, E, R]:
        var captured: Self
        try:
            captured = self.try_clone()
        except error:
            return Effect[Bool, E, R].refused(error^, on_memory)
        return Effect[Bool, E, R].leaf[
            Self, _open_owned_latch[E, R], on_memory
        ](captured^, construction)

    def await_open[
        E: Movable & Deinitable,
        R: HasMemory,
        on_memory: def(MemoryError) thin -> E,
    ](self, mut construction: PreparedMemory) -> Effect[NoneType, E, R]:
        var captured: Self
        try:
            captured = self.try_clone()
        except error:
            return Effect[NoneType, E, R].refused(error^, on_memory)
        return Effect[NoneType, E, R].pending_bounded[
            Self, _AwaitLatch[E], 0, _wait_owned_latch[E, R], on_memory
        ](captured^, construction)


def _make_latch[
    E: Movable & Deinitable, R: HasMemory
](unused: NoneType, mut env: R,) -> Exit[Latch, E]:
    try:
        return Exit[Latch, E].success(Latch(env.memory()))
    except error:
        return Exit[Latch, E].failure(
            BoundedFailureReason[E, 0]
            .refused(Refusal(error.requested, error.available, 0, error.code))
            .into_reason()
        )


def _open_owned_latch[
    E: Movable & Deinitable, R: HasMemory
](selected: Latch, mut env: R,) -> Outcome[Bool, E]:
    return Outcome[Bool, E].success(selected._flag.open())


def _wait_owned_latch[
    E: Movable & Deinitable, R: HasMemory
](selected: Latch, mut env: R,) -> _AwaitLatch[E]:
    try:
        return _AwaitLatch[E](
            selected._flag.wait[
                BoundedFailureReason[E, 0], _interrupted[E], _driver_lost[E]
            ](env.memory())
        )
    except error:
        return _AwaitLatch[E](error^)
