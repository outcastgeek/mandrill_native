"""A reusable native pull owner over the queue's canonical admitted take."""

from ._core import (
    PreparedQueue,
    PreparedQueueItem,
    PreparedQueueTake,
    QueueError,
    _Notice,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome
from ...memory.storage import MemoryError, PreparedMemory, SharedSlot
from ...runtime.poll import RunContext, _poll_operation
from ...runtime.wake import _RunWake


def _poll_take[
    T: Movable & Deinitable
](
    mut take: PreparedQueueTake[T],
    notice: SharedSlot[_Notice],
    native_wake: _RunWake,
    mut rearm: Bool,
    mut terminal: Bool,
    mut context: RunContext,
) raises MemoryError -> Optional[Outcome[PreparedQueueItem[T], QueueError]]:
    if terminal:
        raise MemoryError(MemoryError.Closed)
    if rearm:
        # Refusal must leave the completed take available for manual retry.
        # Retain readiness before rearm changes the take's completion state.
        var wake = native_wake.try_clone()
        if not take._unsafe_rearm(notice):
            return None
        notice._unsafe_mut_pointer()[].wake = wake^
        rearm = False
    var ready = _poll_operation(take, context)
    if case .some(ref outcome) = ready:
        rearm = outcome.is_success()
        terminal = not rearm
    return ready^


struct PreparedQueueReceiver[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Retain one take control and readiness channel across successful pulls.

    A successful pull transfers its actual payload cell to the returned item.
    Rearming reuses the original control; escaped items never borrow that
    control. A non-success queue outcome is terminal, and subsequent pulls
    raise MemoryError.Closed. Dropping withdraws any still-pending take through
    the canonical PreparedQueueTake destructor.
    """

    var _take: PreparedQueueTake[Self.T]
    var _notice: SharedSlot[_Notice]
    var _wake: _RunWake
    var _context: RunContext
    var _rearm: Bool
    var _terminal: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[PreparedQueueTake[Self.T]]()
        _RunWake.audit_capture()

    def __init__(
        out self,
        *,
        var unsafe_take: PreparedQueueTake[Self.T],
        var unsafe_notice: SharedSlot[_Notice],
        var unsafe_wake: _RunWake,
        var unsafe_context: RunContext,
    ):
        """Internal: take must retain its cell; context/wake share readiness."""
        self._take = unsafe_take^
        self._notice = unsafe_notice^
        self._wake = unsafe_wake^
        self._context = unsafe_context^
        self._rearm = False
        self._terminal = False

    @staticmethod
    def prepare(
        queue: PreparedQueue[Self.T],
        operations: PreparedMemory,
        notifications: PreparedMemory,
    ) raises QueueError -> Self:
        """Admit the reusable take and native readiness before any pull."""
        var take = queue.take(operations)
        try:
            var notice = (
                take._unsafe_record.value().value().notice.value().try_clone()
            )
            var wake = _RunWake.prepare(notifications)
            notice._unsafe_mut_pointer()[].wake = wake.try_clone()
            notice._unsafe_mut_pointer()[].keep_wake = True
            var context = RunContext()
            context._wake = wake.try_clone()
            take._unsafe_reusable = True
            return Self(
                unsafe_take=take^,
                unsafe_notice=notice^,
                unsafe_wake=wake^,
                unsafe_context=context^,
            )
        except error:
            raise QueueError(QueueError.memory_refused, error^)

    def poll_take(
        mut self,
        mut context: RunContext,
    ) raises MemoryError -> Optional[
        Outcome[PreparedQueueItem[Self.T], QueueError]
    ]:
        """Poll with the caller's cancellation/readiness context."""
        return _poll_take(
            self._take,
            self._notice,
            self._wake,
            self._rearm,
            self._terminal,
            context,
        )

    def take(mut self) -> _ReceiverPull[Self.T, origin_of(self)]:
        """Borrow this receiver until one native pull has settled."""
        return _ReceiverPull[Self.T, origin_of(self)](Pointer(to=self))

    def request_interrupt(mut self):
        self._take.request_interrupt()
        self._wake.notify()

    def __deinit__(deinit self):
        # Remove queue links before retiring the receiver's readiness owners.
        _ = self._take^
        _ = self._notice^
        _ = self._context^
        _ = self._wake^


@fieldwise_init
struct _ReceiverPull[T: Movable & Deinitable, origin: MutOrigin](Movable):
    """An origin-bound native await token; no receiver pointer is erased."""

    var _receiver: Pointer[PreparedQueueReceiver[Self.T], Self.origin]

    @inline(.always)
    def __await__(
        deinit self,
    ) -> Outcome[PreparedQueueItem[Self.T], QueueError]:
        while True:
            try:
                var ready = _poll_take(
                    self._receiver[]._take,
                    self._receiver[]._notice,
                    self._receiver[]._wake,
                    self._receiver[]._rearm,
                    self._receiver[]._terminal,
                    self._receiver[]._context,
                )
                if ready:
                    return ready.take()
            except error:
                self._receiver[]._terminal = True
                return Outcome[PreparedQueueItem[Self.T], QueueError].failure(
                    QueueError(QueueError.memory_refused, error^)
                )
            _ = self._receiver[]._wake.__await__()


def native_receiver[
    T: Movable & Deinitable
](queue: PreparedQueue[T],) raises MemoryError -> PreparedQueueReceiver[T]:
    """Select the queue's retained taker, notification and control capabilities.

    Low-level queues without prepared native capabilities refuse rather than
    borrowing unrelated storage. The canonical take constructor selects the
    queue's retained controls for its cancellation observation.
    """
    if (
        not queue._unsafe_takers
        or not queue._unsafe_notifications
        or not queue._unsafe_controls
    ):
        raise MemoryError(MemoryError.MissingRuntimeStorage)
    try:
        return PreparedQueueReceiver[T].prepare(
            queue,
            queue._unsafe_takers.value(),
            queue._unsafe_notifications.value(),
        )
    except error:
        if case .some(reason) = error.memory:
            raise reason.copy()
        raise MemoryError(MemoryError.UnsupportedRunContract)
