"""Preadmitted shutdown authority independent of the socket's last owner."""
from std.builtin.rebind import rebind_var
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, Defect
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.poll import RunContext
from ..runtime.service_driver import _ServiceDriver, _DrainState
from ..runtime.wake import _WakeCell
from ..memory.layout import MemoryLayout
from ..concurrent.deferred import _State as _DeferredState, _WaitRecord
from ..concurrent.latch import PreparedLatch, PreparedLatchWait
from ..http.memory import HttpProviderDrain
from .transport import WebSocket
from .errors import WebSocketError


@fieldwise_init
struct _ShutdownResult(Movable):
    var abort_error: Optional[WebSocketError]
    var dispose_error: Optional[Defect]


@fieldwise_init
struct _ShutdownState[S: WebSocket](Movable, UnsafeAuditedCapture):
    var draining: Optional[HttpProviderDrain]
    var disposing: Optional[Self.S.Dispose]
    var completed: PreparedLatch
    var report: Optional[_ShutdownResult]
    var context: Optional[RunContext]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S.Dispose]()


def _poll_shutdown[
    S: WebSocket
](state: SharedSlot[_ShutdownState[S]], mut context: RunContext) -> Bool:
    var pointer = state._unsafe_mut_pointer()
    # An unused reservation has no accepted socket and must not wait for the
    # still-open operation-admission gate during preacceptance rollback.
    if not pointer[].disposing:
        _ = pointer[].completed.open()
        return True
    if pointer[].context:
        var wake = context._wake.take()
        context = pointer[].context.take()
        context._wake = wake^
    context.mask_depth = max(1, context.mask_depth)
    if pointer[].draining:
        if not pointer[].draining.value().poll_ready(context):
            return False
        pointer[].draining = None
    # Dispose stays in this R-owned slot from bind through terminal settlement.
    var pending = pointer[].disposing.value().poll(context)
    guard case .some(var raw) = pending^ else:
        return False
    var disposed = rebind_var[Outcome[NoneType, Defect]](raw^)
    try:
        _ = disposed^.take()
    except error:
        pointer[].report.value().dispose_error = error^
    pointer[].disposing = None
    _ = pointer[].completed.open()
    _ = state
    return True


struct _Shutdown[S: WebSocket](Movable, UnsafeAuditedCapture):
    comptime Driver = _ServiceDriver[
        _ShutdownState[Self.S], _poll_shutdown[Self.S]
    ]
    var state: SharedSlot[_ShutdownState[Self.S]]
    var driver: Optional[Self.Driver]
    var waiter: PreparedLatchWait
    var claimed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S.Dispose]()

    def __init__(
        out self,
        var state: SharedSlot[_ShutdownState[Self.S]],
        var driver: Self.Driver,
        var waiter: PreparedLatchWait,
    ):
        self.state = state^
        self.driver = driver^
        self.waiter = waiter^
        self.claimed = False

    @staticmethod
    def prepare(
        memory: PreparedMemory, var draining: HttpProviderDrain
    ) raises MemoryError -> Self:
        var completed = PreparedLatch(memory)
        var waiter = PreparedLatchWait(completed._state.wait(memory))
        var state = (
            memory.reserve[_ShutdownState[Self.S]]()
            .initialize(
                _ShutdownState[Self.S](draining^, None, completed^, None, None)
            )
            .share()
        )
        var driver = Self.Driver.prepare(memory, state.try_clone())
        return Self(state^, driver^, waiter^)

    @staticmethod
    def layout() -> MemoryLayout:
        return (
            MemoryLayout.of[_ShutdownState[Self.S]]()
            .maximum(MemoryLayout.of[_DrainState[_ShutdownState[Self.S]]]())
            .maximum(MemoryLayout.of[_WakeCell]())
            .maximum(MemoryLayout.of[_DeferredState[NoneType, NoneType]]())
            .maximum(MemoryLayout.of[_WaitRecord]())
        )

    def bind(mut self, var disposing: Self.S.Dispose):
        # Called exactly once by the infallible accepted-socket handoff.
        self.state._unsafe_mut_pointer()[].disposing = disposing^

    def capture_context(mut self, context: RunContext) raises MemoryError:
        self.state._unsafe_mut_pointer()[].context = context._cleanup_context()

    def claim(mut self) -> Bool:
        # The enclosing socket gate serializes claim, before abort begins.
        if self.claimed:
            return False
        self.claimed = True
        return True

    def begin(mut self, var abort_error: Optional[WebSocketError]):
        self.state._unsafe_mut_pointer()[].report = _ShutdownResult(
            abort_error^, None
        )
        if self.driver:
            self.driver.value().start()

    def poll(mut self, mut context: RunContext) -> Optional[_ShutdownResult]:
        var depth = context.mask_depth
        context.mask_depth = max(1, depth)
        var ready = self.waiter.poll(context)
        context.mask_depth = depth
        if not ready:
            return None
        _ = ready^
        return self.join()

    def join(mut self) -> Optional[_ShutdownResult]:
        if self.driver:
            self.driver.take().finish()
        return (
            self.state._unsafe_mut_pointer()[]
            .report.take() if self.state.value()
            .report else None
        )

    def __deinit__(deinit self):
        # The enclosing Inner invokes begin while its socket is still alive.
        # Unbound reservations are safe to join without a lifecycle target.
        if self.driver:
            self.driver.take().finish()
