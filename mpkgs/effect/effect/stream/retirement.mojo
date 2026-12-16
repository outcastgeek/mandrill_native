"""Preadmitted stream retirement custody independent of the pull owner."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Exit
from ..core.outcome import CleanupRecord, FailureReason
from ..memory.layout import MemoryLayout
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    Reservation,
    SlotLease,
    SharedSlot,
)
from ..runtime.poll import RunContext
from ..runtime.service_driver import _ServiceDriver, _DrainState
from ..runtime.wake import _WakeCell
from ..scope.owner import finish_cleanup
from .protocol import PreparedStreamPull, _require_owned_pull


struct _StreamState[P: PreparedStreamPull](Movable, UnsafeAuditedCapture):
    var _source: Optional[SlotLease[Self.P]]
    var _cleanup: Optional[Reservation[CleanupRecord[Self.P.Error]]]
    var _primary: Optional[Exit[NoneType, Self.P.Error]]
    var _closed: Bool
    var _interrupt_delivered: Bool
    var _report: Optional[Exit[NoneType, Self.P.Error]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _require_owned_pull[Self.P]()
        require_owned_capture[SlotLease[Self.P]]()
        require_owned_capture[Reservation[CleanupRecord[Self.P.Error]]]()
        require_owned_capture[Exit[NoneType, Self.P.Error]]()

    def __init__(out self):
        self._source = None
        self._cleanup = None
        self._primary = None
        self._closed = False
        self._interrupt_delivered = False
        self._report = None

    def request_interrupt(mut self):
        if not self._closed and not self._interrupt_delivered:
            self._interrupt_delivered = True
            if case .some(ref source) = self._source:
                source.value().request_interrupt()

    def begin_close(mut self, var primary: Exit[NoneType, Self.P.Error]):
        if not self._closed and not self._primary:
            self._primary = primary^

    def is_closed(self) -> Bool:
        return self._closed

    def _poll_retirement(mut self, mut context: RunContext) -> Bool:
        if self._closed or not self._source:
            return True
        if context.interrupted():
            self.request_interrupt()
        if not self._primary:
            if context.interrupted():
                self._primary = Exit[NoneType, Self.P.Error].failure(
                    FailureReason[Self.P.Error].interrupted()
                )
            else:
                self._primary = Exit[NoneType, Self.P.Error].success(None)
        if context.interrupted() and self._primary.value().is_success():
            self._primary = Exit[NoneType, Self.P.Error].failure(
                FailureReason[Self.P.Error].interrupted()
            )
        context.mask_depth += 1
        var closing = self._source.value().value().poll_close(context)
        context.mask_depth -= 1
        if not closing:
            return False
        self._report = finish_cleanup(
            self._primary.take(), closing.take(), self._cleanup.take()
        )
        self._source = None
        self._closed = True
        return True

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.P.Error]]:
        if not self._poll_retirement(context):
            return None
        return self.take_report()

    def take_report(mut self) -> Exit[NoneType, Self.P.Error]:
        if self._report:
            return self._report.take()
        return Exit[NoneType, Self.P.Error].success(None)


def _poll_stream_retirement[
    P: PreparedStreamPull
](state: SharedSlot[_StreamState[P]], mut context: RunContext) -> Bool:
    # The pull owner stops accessing state before starting this worker and joins
    # before reading its report. Empty admission rollback has no source to close.
    var pointer = state._unsafe_mut_pointer()
    if pointer[]._closed or not pointer[]._source:
        return True
    context.request_cancel()
    var settled = pointer[]._poll_retirement(context)
    _ = state
    return settled


struct _StreamShutdown[P: PreparedStreamPull](Movable, UnsafeAuditedCapture):
    comptime Driver = _ServiceDriver[
        _StreamState[Self.P], _poll_stream_retirement[Self.P]
    ]
    var _state: SharedSlot[_StreamState[Self.P]]
    var _driver: Optional[Self.Driver]

    @staticmethod
    @inline(.always)
    def audit_capture():
        _require_owned_pull[Self.P]()
        require_owned_capture[SharedSlot[_StreamState[Self.P]]]()
        require_owned_capture[Self.Driver]()

    def __init__(
        out self,
        var state: SharedSlot[_StreamState[Self.P]],
        var driver: Self.Driver,
    ):
        self._state = state^
        self._driver = driver^

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        _require_owned_pull[Self.P]()
        var state = (
            memory.reserve[_StreamState[Self.P]]()
            .initialize(_StreamState[Self.P]())
            .share()
        )
        var driver = Self.Driver.prepare(memory, state.try_clone())
        return Self(state^, driver^)

    @staticmethod
    def layout() -> MemoryLayout:
        return (
            MemoryLayout.of[_StreamState[Self.P]]()
            .maximum(MemoryLayout.of[_DrainState[_StreamState[Self.P]]]())
            .maximum(MemoryLayout.of[_WakeCell]())
        )

    def _unsafe_state(mut self) -> ref[self] _StreamState[Self.P]:
        """Unsafe: only access before start or after joining the worker."""
        return self._state._unsafe_mut_pointer()[]

    def bind(
        mut self,
        var source: SlotLease[Self.P],
        var cleanup: Reservation[CleanupRecord[Self.P.Error]],
    ):
        # The cold worker cannot observe the infallible accepted-source handoff.
        self._unsafe_state()._source = source^
        self._unsafe_state()._cleanup = cleanup^

    def join(mut self) -> Exit[NoneType, Self.P.Error]:
        if self._driver:
            if self._unsafe_state()._closed:
                if self._driver.value().discard_if_cold():
                    self._driver = None
                    return self._unsafe_state().take_report()
            else:
                self._unsafe_state().request_interrupt()
                self._unsafe_state().begin_close(
                    Exit[NoneType, Self.P.Error].failure(
                        FailureReason[Self.P.Error].interrupted()
                    )
                )
            self._driver.take().finish()
        return self._unsafe_state().take_report()

    def __deinit__(deinit self):
        _ = self.join()
