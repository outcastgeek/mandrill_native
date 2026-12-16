"""A dependent prepared successor through the existing admitted sequence."""
from .prepared_protocol import Description, Then
from .prepared_successor import ReservedDescription
from .poll import RunContext
from ..memory.storage import PreparedMemory, MemoryError
from ..core.capture import require_owned_capture
from ..core.outcome import FailureReason


@fieldwise_init
struct PreparedThenBind[
    L: Description,
    N: Description,
    F: Movable & Deinitable,
    select: def(N.Environment) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var L.Value) thin -> N,
    on_capacity: def(MemoryError) thin -> N.Error,
](Description):
    comptime Successor = ReservedDescription[
        Self.N, Self.select, Self.on_capacity
    ]
    comptime Sequence = Then[Self.L, Self.Successor, Self.F, Self._make_next]
    comptime Value = Self.N.Value
    comptime Error = Self.L.Error
    comptime Environment = Self.L.Environment
    comptime Admission = Self.Sequence.Admission
    comptime Operation = Self.Sequence.Operation
    var left: Self.L
    var factory_capture: Self.F

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.N.Error == Self.L.Error
        ), "prepared successor errors must match"
        comptime assert (
            Self.N.Environment == Self.L.Environment
        ), "prepared successor environments must match"
        require_owned_capture[Self.L]()
        require_owned_capture[Self.N]()
        require_owned_capture[Self.F]()
        Self.Sequence.audit_capture()

    @staticmethod
    def _make_next(
        var capture: Self.F, var value: Self.L.Value
    ) -> Self.Successor:
        return Self.Successor(Self.factory(capture^, value^))

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.Environment,
        context: RunContext,
    ) raises FailureReason[Self.Error] -> Self.Admission:
        # Then admits the successor cell and N's own admission before left starts.
        return Self.Sequence.admit(memory, environment, context)

    def take_parts(deinit self) -> Tuple[Self.L, Self.F]:
        return self.left^, self.factory_capture^

    def start(
        deinit self,
        var admission: Self.Admission,
        mut environment: Self.Environment,
        context: RunContext,
    ) -> Self.Operation:
        var left, capture = self^.take_parts()
        var sequence = Self.Sequence(left^, capture^)
        return sequence^.start(admission^, environment, context)
