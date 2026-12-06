"""Reusable pending acquisition with an explicitly acknowledged native result."""
from std.atomic import Atomic
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, EffectConstruction
from effect.core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from effect.memory.storage import SharedSlot, MemoryError
from effect.runtime.poll import PendingOperation, RunContext
from effect.websocket.owner import OwnedWebSocket
from effect.websocket.errors import WebSocketError
from support import Socket, Environment, Facts, owned_socket


struct AcquireControl(Movable):
    var ready: Atomic[Int64]
    var fail: Atomic[Int64]
    var started: Atomic[Int64]
    var interrupts: Atomic[Int64]

    def __init__(out self):
        self.ready = Atomic[Int64](0)
        self.fail = Atomic[Int64](0)
        self.started = Atomic[Int64](0)
        self.interrupts = Atomic[Int64](0)


@fieldwise_init
struct _Capture(Movable, UnsafeAuditedCapture):
    var facts: SharedSlot[Facts]
    var control: SharedSlot[AcquireControl]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()
        require_owned_capture[SharedSlot[AcquireControl]]()


@fieldwise_init
struct _Acquire(PendingOperation, UnsafeAuditedCapture):
    comptime A = OwnedWebSocket[Socket]
    comptime E = FailureReason[WebSocketError]
    var socket: Optional[Self.A]
    var control: SharedSlot[AcquireControl]
    var started: Bool
    var interrupted: Bool
    var done: Bool

    @staticmethod
    def audit_capture():
        require_owned_capture[OwnedWebSocket[Socket]]()
        require_owned_capture[SharedSlot[AcquireControl]]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if not self.interrupted:
            self.interrupted = True
            _ = self.control._unsafe_mut_pointer()[].interrupts.fetch_add(1)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if not self.started:
            self.started = True
            _ = self.control._unsafe_mut_pointer()[].started.fetch_add(1)
            return None
        if self.control.value().ready.load() == 0:
            return None
        self.done = True
        if self.socket:
            # The accepted native owner is handed to the adopter before a
            # caller cancellation checkpoint can replace this receipt.
            context._preserve_terminal_success = True
            return Outcome[Self.A, Self.E].success(self.socket.take())
        return Outcome[Self.A, Self.E].failure(
            Self.E.expected(WebSocketError.closed())
        )

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        self.request_interrupt()
        var context = RunContext()
        while True:
            if case .some(var outcome) = self.poll(context):
                return outcome^


def _make(
    capture: _Capture, mut env: Environment, context: RunContext
) raises MemoryError -> _Acquire:
    var socket: Optional[OwnedWebSocket[Socket]] = None
    if capture.control.value().fail.load() == 0:
        socket = owned_socket(capture.facts, env.memory())
    return _Acquire(socket^, capture.control.try_clone(), False, False, False)


def pending(
    construction: EffectConstruction[WebSocketError, Environment],
    facts: SharedSlot[Facts],
    control: SharedSlot[AcquireControl],
) raises MemoryError -> Effect[
    OwnedWebSocket[Socket], WebSocketError, Environment
]:
    return Effect[
        OwnedWebSocket[Socket], WebSocketError, Environment
    ].pending_reason_with_storage[_Capture, _Acquire, _make](
        construction, _Capture(facts.try_clone(), control.try_clone())
    )
