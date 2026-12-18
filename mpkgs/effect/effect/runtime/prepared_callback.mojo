"""A synchronous prepared callback using the canonical description cursor."""
from .prepared_protocol import Description
from .poll import PendingOperation, RunContext
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    Reservation,
    SlotLease,
)


struct _CallbackOperation[
    G: Movable & Deinitable,
    B: Movable & Deinitable,
    Error: Movable & Deinitable,
    R: HasMemory,
    invoke: def(G, mut R) thin -> Outcome[B, Error],
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.B
    comptime E = FailureReason[Self.Error]
    var callback: Optional[SlotLease[Self.G]]
    var _unsafe_environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var interrupted: Bool

    def __init__(
        out self,
        var callback: SlotLease[Self.G],
        *,
        unsafe_environment: Pointer[Self.R, MutUnsafeUntrackedOrigin],
    ):
        self.callback = callback^
        self._unsafe_environment = unsafe_environment
        self.interrupted = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.G]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.Error]()
        require_owned_capture[Self.R]()
        # Description.start supplies only the enclosing graph's pinned R.
        # This operation and its callback retire before that R can retire.

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self.callback:
            return None
        var callback = self.callback.take()
        if self.interrupted or context.interrupted():
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        # Taking the cell first makes this a single entry, including terminal
        # errors. Its owner remains live throughout the synchronous invocation.
        var result = Self.invoke(callback.value(), self._unsafe_environment[])
        try:
            return Outcome[Self.A, Self.E].success(result^.take())
        except error:
            return Outcome[Self.A, Self.E].failure(Self.E.expected(error^))

    def request_interrupt(mut self):
        self.interrupted = True

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self.callback = None
        return self.driver_lost()

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        return Outcome[Self.A, Self.E].failure(self.settle_driver_loss())


@fieldwise_init
struct PreparedCallback[
    G: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    select: def(R) thin raises MemoryError -> PreparedMemory,
    invoke: def(G, mut R) thin -> Outcome[B, E],
    on_capacity: def(MemoryError) thin -> E,
](Description):
    comptime Value = Self.B
    comptime Error = Self.E
    comptime Environment = Self.R
    comptime Admission = Reservation[Self.G]
    comptime Operation = _CallbackOperation[
        Self.G, Self.B, Self.E, Self.R, Self.invoke
    ]
    var callback: Self.G

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Operation.audit_capture()

    @staticmethod
    def admit(
        memory: PreparedMemory, environment: Self.R, context: RunContext
    ) raises FailureReason[Self.E] -> Self.Admission:
        # The selected execution authority, rather than construction memory,
        # admits the real callback cell before predecessor business can run.
        try:
            var selected = Self.select(environment)
            return selected.reserve[Self.G]()
        except error:
            raise FailureReason[Self.E].expected(Self.on_capacity(error))

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.R,
        context: RunContext,
    ) -> Self.Operation:
        return Self.Operation(
            admission^.initialize(self.callback^),
            unsafe_environment=Pointer[Self.R, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=environment))
            ),
        )
