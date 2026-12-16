"""Dependent scheduled futures through the existing admitted sequence."""

from ..prepared_protocol import Description, Then
from ..poll import RunContext
from ..max_cpu import HasMAXTaskProvider
from ..native_context import FutureFactory
from ...core.capture import require_owned_capture
from ...core.outcome import FailureReason, Outcome
from ...memory.storage import HasMemory, PreparedMemory, MemoryError
from ...memory.layout import MemoryLayout
from .scheduled_successor import ScheduledSuccessor


@fieldwise_init
struct PreparedScheduledBind[
    L: Description,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXTaskProvider & Deinitable,
    F: Movable & Deinitable,
    G: FutureFactory & Deinitable,
    project: def(R) thin raises MemoryError -> R,
    pool: def(R) thin raises MemoryError -> PreparedMemory,
    factory: def(var F, var L.Value) thin -> G,
    on_capacity: def(MemoryError) thin -> E,
](Description):
    comptime Successor = ScheduledSuccessor[
        Self.L.Value,
        Self.F,
        Self.G,
        Self.B,
        Self.E,
        Self.R,
        Self.project,
        Self.pool,
        Self.factory,
        Self.on_capacity,
    ]
    comptime Sequence = Then[Self.L, Self.Successor, Self.F, Self._make_next]
    comptime Value = Self.B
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
            Self.L.Error == Self.E
        ), "prepared scheduled errors must match"
        comptime assert (
            Self.L.Environment == Self.R
        ), "prepared scheduled environments must match"
        comptime assert (
            Self.G.Value == Outcome[Self.B, Self.E]
        ), "prepared scheduled future value must equal Outcome[B, E]"
        comptime assert (
            Self.G.Environment == Self.R
        ), "prepared scheduled future environment must equal R"
        Self.Successor.audit_capture()
        require_owned_capture[Self.L]()
        require_owned_capture[Self.L.Value]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.G]()
        Self.Sequence.audit_capture()

    @staticmethod
    def execution_layout() raises MemoryError -> MemoryLayout:
        return (
            Self.Successor.execution_layout()
            .maximum(MemoryLayout.of[Self.Sequence]())
            .maximum(MemoryLayout.of[Self.Admission]())
            .maximum(MemoryLayout.of[Self.Operation]())
        )

    @staticmethod
    def _make_next(
        var capture: Self.F, var value: Self.L.Value
    ) -> Self.Successor:
        return Self.Successor(capture^, value^)

    @staticmethod
    def admit(
        memory: PreparedMemory,
        environment: Self.Environment,
        context: RunContext,
    ) raises FailureReason[Self.Error] -> Self.Admission:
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
