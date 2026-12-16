"""A real reserved successor cell retained through its prepared operation."""
from std.builtin.rebind import rebind_var
from .prepared_protocol import Description
from .poll import PendingOperation, RunContext
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..memory.storage import PreparedMemory, MemoryError, Reservation, SlotLease


@fieldwise_init
struct _SuccessorCell[N: Description](Movable, UnsafeAuditedCapture):
    var description: Optional[Self.N]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.N]()


struct _SuccessorOperation[N: Description](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Self.N.Value
    comptime E = FailureReason[Self.N.Error]
    var running: Optional[Self.N.Operation]
    var cell: Optional[SlotLease[_SuccessorCell[Self.N]]]

    def __init__(
        out self,
        var running: Self.N.Operation,
        var cell: SlotLease[_SuccessorCell[Self.N]],
    ):
        self.running = running^
        self.cell = cell^

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.N.Operation.A == Self.A
        ), "successor value role must match"
        comptime assert (
            Self.N.Operation.E == Self.E
        ), "successor failure role must match"
        require_owned_capture[Self.N]()
        require_owned_capture[Self.N.Operation]()
        require_owned_capture[Self.N.Admission]()

    def __deinit__(deinit self):
        # A running operation may retain state associated with the reserved
        # description. Retire it before returning that physical cell.
        _ = self.running^
        _ = self.cell^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self.running:
            return None
        var result = self.running.value().poll(context)
        if not result:
            return None
        self.running = None
        self.cell = None
        return rebind_var[Outcome[Self.A, Self.E]](result.take())

    def request_interrupt(mut self):
        if self.running:
            self.running.value().request_interrupt()

    def cancelled(self) -> Self.E:
        if self.running:
            return rebind_var[Self.E](self.running.value().cancelled())
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        if self.running:
            return rebind_var[Self.E](self.running.value().driver_lost())
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if not self.running:
            return Outcome[Self.A, Self.E].failure(self.driver_lost())
        var result = self.running.value().settle_driver_loss_outcome()
        self.running = None
        self.cell = None
        return rebind_var[Outcome[Self.A, Self.E]](result^)

    def settle_driver_loss(mut self) -> Self.E:
        if not self.running:
            return self.driver_lost()
        var reason = self.running.value().settle_driver_loss()
        self.running = None
        self.cell = None
        return rebind_var[Self.E](reason^)


@fieldwise_init
struct ReservedDescription[
    N: Description,
    select: def(N.Environment) thin raises MemoryError -> PreparedMemory,
    on_capacity: def(MemoryError) thin -> N.Error,
](Description):
    comptime Value = Self.N.Value
    comptime Error = Self.N.Error
    comptime Environment = Self.N.Environment
    comptime Cell = _SuccessorCell[Self.N]
    comptime Admission = Tuple[Self.N.Admission, Reservation[Self.Cell]]
    comptime Operation = _SuccessorOperation[Self.N]
    var description: Self.N

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Operation.audit_capture()

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.Environment,
        context: RunContext,
    ) raises FailureReason[Self.Error] -> Self.Admission:
        var inner = Self.N.admit(memory, environment, context)
        var cell: Reservation[Self.Cell]
        try:
            var selected = Self.select(environment)
            cell = selected.reserve[Self.Cell]()
        except error:
            # The already admitted inner ownership rolls back on this exit.
            raise FailureReason[Self.Error].expected(Self.on_capacity(error))
        return inner^, cell^

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.Environment,
        context: RunContext,
    ) -> Self.Operation:
        var inner, reserved = admission^
        var description: Optional[Self.N] = self.description^
        var cell = reserved^.initialize(Self.Cell(description^))
        # Exclusive SlotLease.value() is the only mutable projection needed;
        # no pointer cast or second recipe reservation participates in start.
        var successor = cell.value().description.take()
        var running = successor^.start(inner^, environment, context)
        return Self.Operation(running^, cell^)
